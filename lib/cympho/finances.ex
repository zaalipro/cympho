defmodule Cympho.Finances do
  import Ecto.Query, warn: false

  alias Ecto.Multi
  alias Cympho.{Agents, Companies, Issues, Wakes}
  alias Cympho.Repo

  alias Cympho.Finances.TokenUsage
  alias Cympho.Finances.BudgetPolicy
  alias Cympho.Finances.BudgetIncident
  alias Cympho.Finances.FinanceEvent
  alias Cympho.Finances.Biller
  alias Cympho.Finances.Pricing
  alias Cympho.Finances.WorkProduct
  alias Cympho.HeartbeatEngine
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues.Issue
  alias Cympho.Orchestrator.Dispatcher
  alias Cympho.Companies.Company
  alias Cympho.OwnerAttention
  alias Cympho.Wakes.AgentWake

  require Logger

  @active_run_statuses ~w(pending queued running)
  @active_wake_statuses ~w(pending running)
  @incomplete_enforcement "incomplete"
  @complete_enforcement "complete"
  @not_applicable_enforcement "not_applicable"

  # Token Usage

  def list_token_usages(company_id, opts \\ []) do
    TokenUsage
    |> where(company_id: ^company_id)
    |> maybe_filter(:agent_id, opts[:agent_id])
    |> maybe_filter(:project_id, opts[:project_id])
    |> maybe_filter(:goal_id, opts[:goal_id])
    |> maybe_filter(:issue_id, opts[:issue_id])
    |> maybe_filter(:provider, opts[:provider])
    |> maybe_filter(:model, opts[:model])
    |> order_by(desc: :inserted_at)
    |> maybe_paginate(opts)
    |> Repo.all()
  end

  def get_token_usage!(id), do: Repo.get!(TokenUsage, id)

  def get_token_usage(id) do
    case Repo.get(TokenUsage, id) do
      nil -> {:error, :not_found}
      token_usage -> {:ok, token_usage}
    end
  end

  def record_token_usage(attrs) do
    with :ok <- validate_heartbeat_run_scope(attrs) do
      case existing_heartbeat_run_usage(attrs) do
        %TokenUsage{} = usage -> settle_heartbeat_run_usage(usage, attrs)
        nil -> do_record_token_usage(attrs)
      end
    end
  end

  defp do_record_token_usage(attrs) do
    Multi.new()
    |> Multi.run(:attrs, fn _repo, _changes -> {:ok, canonical_run_usage(attrs)} end)
    |> Multi.insert(:token_usage, &TokenUsage.changeset(%TokenUsage{}, &1.attrs))
    |> Multi.insert(:finance_event, fn %{token_usage: tu} ->
      FinanceEvent.changeset(%FinanceEvent{}, %{
        company_id: tu.company_id,
        token_usage_id: tu.id,
        event_type: "token_usage",
        amount_usd: tu.cost_usd,
        description: "Token usage: #{tu.provider}/#{tu.model}"
      })
    end)
    |> Multi.run(:budget_evaluation, fn _repo, %{token_usage: token_usage} ->
      check_budget_thresholds(token_usage)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, result} ->
        finish_usage_record(result)

      {:error, :token_usage, %Ecto.Changeset{} = changeset, changes} ->
        case existing_heartbeat_run_usage(attrs, changeset) do
          %TokenUsage{} = token_usage ->
            settle_heartbeat_run_usage(token_usage, attrs)

          nil ->
            {:error, :token_usage, changeset, changes}
        end

      {:error, failed_operation, failed_value, changes} ->
        {:error, failed_operation, failed_value, changes}
    end
  end

  defp finish_usage_record(%{token_usage: token_usage, budget_evaluation: evaluation}) do
    enforce_hard_stops(evaluation.blocked_policies)

    if evaluation.blocked_policies == [] do
      {:ok, token_usage}
    else
      # The provider spend already happened. Keep the usage, finance
      # event, and incident committed, then reject future work.
      {:error, :budget_blocked}
    end
  end

  # A run's first ledger row takes the run's committed totals under the run
  # row lock its usage writes hold, so a delayed write cannot insert (and
  # evaluate budgets against) totals a later correction already replaced. As
  # in settlement, a cost matching the run's 6-place column keeps its precision.
  defp canonical_run_usage(%{heartbeat_run_id: run_id} = attrs) when is_binary(run_id) do
    case Run |> where([r], r.id == ^run_id) |> lock("FOR UPDATE") |> Repo.one() do
      %Run{} = run ->
        run_cost = run.cost_usd || Decimal.new("0")

        cost =
          case attrs[:cost_usd] do
            %Decimal{} = cost -> if Decimal.eq?(Decimal.round(cost, 6), run_cost), do: cost
            _cost -> nil
          end

        attrs
        |> Map.delete(:total_tokens)
        |> Map.merge(%{
          input_tokens: run.input_tokens || 0,
          output_tokens: run.output_tokens || 0,
          cost_usd: cost || run_cost,
          metadata:
            Map.merge(
              attrs[:metadata] || %{},
              Map.take(run.run_metadata || %{}, ["accounting", "pricing"])
            )
        })

      nil ->
        attrs
    end
  end

  defp canonical_run_usage(attrs), do: attrs

  # A run's usage can be settled again after its ledger row exists (late,
  # corrected or reconciled reports). The row mirrors the run, so it is moved
  # to the run's current totals under the run and row locks, taken in the
  # run-then-ledger order of a first write: a run usage write cannot commit
  # between this read and the budget evaluation, whichever settlement commits
  # last reads the newest run, and a repeated settlement is a no-op.
  # The run's cost column keeps 6 places, so a cost that matches it there is
  # unchanged. A cost change commits with its finance event and budget
  # evaluation: an adjustment when it rises, a credit when it falls.
  defp settle_heartbeat_run_usage(%TokenUsage{id: id, heartbeat_run_id: run_id}, attrs) do
    Repo.transaction(fn ->
      run = Run |> where([r], r.id == ^run_id) |> lock("FOR UPDATE") |> Repo.one!()
      current = TokenUsage |> where([t], t.id == ^id) |> lock("FOR UPDATE") |> Repo.one!()
      run_cost = run.cost_usd || Decimal.new("0")

      cost =
        if Decimal.eq?(Decimal.round(current.cost_usd, 6), run_cost),
          do: current.cost_usd,
          else: run_cost

      delta = Decimal.sub(cost, current.cost_usd)

      settled = %{
        input_tokens: max(current.input_tokens, run.input_tokens || 0),
        output_tokens: max(current.output_tokens, run.output_tokens || 0),
        cost_usd: cost
      }

      if settled.input_tokens == current.input_tokens and
           settled.output_tokens == current.output_tokens and Decimal.eq?(delta, 0) do
        %{token_usage: current, budget_evaluation: %{blocked_policies: []}}
      else
        metadata =
          (current.metadata || %{})
          |> Map.merge(attrs[:metadata] || %{})
          |> Map.merge(Map.take(run.run_metadata || %{}, ["accounting", "pricing"]))

        token_usage =
          current
          |> TokenUsage.changeset(Map.put(settled, :metadata, metadata))
          |> Repo.update()
          |> unwrap_or_rollback()

        if Decimal.eq?(delta, 0) do
          %{token_usage: token_usage, budget_evaluation: %{blocked_policies: []}}
        else
          %FinanceEvent{}
          |> FinanceEvent.changeset(%{
            company_id: token_usage.company_id,
            token_usage_id: token_usage.id,
            event_type: if(Decimal.positive?(delta), do: "adjustment", else: "credit"),
            amount_usd: Decimal.abs(delta),
            description: "Token usage settlement: #{token_usage.provider}/#{token_usage.model}"
          })
          |> Repo.insert()
          |> unwrap_or_rollback()

          %{
            token_usage: token_usage,
            budget_evaluation: token_usage |> check_budget_thresholds() |> unwrap_or_rollback()
          }
        end
      end
    end)
    |> case do
      {:ok, result} -> finish_usage_record(result)
      {:error, reason} -> {:error, reason}
    end
  end

  defp unwrap_or_rollback({:ok, value}), do: value
  defp unwrap_or_rollback({:error, reason}), do: Repo.rollback(reason)

  def aggregate_usage(company_id, opts \\ []) do
    period = Keyword.get(opts, :period, "monthly")

    TokenUsage
    |> where(company_id: ^company_id)
    |> maybe_filter(:agent_id, opts[:agent_id])
    |> maybe_filter(:project_id, opts[:project_id])
    |> maybe_filter(:goal_id, opts[:goal_id])
    |> maybe_filter(:issue_id, opts[:issue_id])
    |> filter_by_period(period, opts[:from], opts[:to])
    |> select([t], %{
      total_tokens: sum(t.total_tokens),
      total_cost: sum(t.cost_usd),
      count: count(t.id)
    })
    |> Repo.one()
  end

  @doc """
  Checks active hard-stop policies before a runtime run is created.

  The returned shape is shared by both `Runtime.preflight/3` and the
  heartbeat run creator so callers cannot bypass a committed hard stop by
  skipping the higher-level preflight.
  """
  @spec check_runtime_budget(map(), map()) :: {:ok, map()} | {:error, {:budget_blocked, map()}}
  def check_runtime_budget(issue, agent) when is_map(issue) and is_map(agent) do
    company_id = Map.get(issue, :company_id) || Map.get(agent, :company_id)

    blocked_policy =
      company_id
      |> active_budget_policies()
      |> Enum.find(fn policy ->
        policy.action_on_exceed == "block" and
          policy_applies_to_runtime?(policy, issue, agent) and
          budget_exhausted?(policy)
      end)

    case blocked_policy do
      nil ->
        {:ok, %{status: "available"}}

      %BudgetPolicy{} = policy ->
        {:error,
         {:budget_blocked,
          %{
            policy_id: policy.id,
            scope: policy.scope,
            scope_id: policy.scope_id,
            period: policy.period,
            limit_usd: Decimal.to_string(policy.budget_limit_usd)
          }}}
    end
  end

  @doc """
  Returns the run's pricing snapshot for the resolved `adapter_config`, the
  same snapshot its usage is later settled against.

  Refuses a runtime whose spend cannot be priced while an enforced USD hard
  stop applies to the run, so the stop cannot be bypassed by a runtime that
  records no cost. Flat-rate agents, cost-reporting runtimes, and token
  runtimes with pricing for the resolved model pass.

  Options:
    * `:fallback?` - the run is on a fallback runtime profile, not the
      agent's own: the agent's flat_rate does not cover it.
    * `:fallback_pricing` - the fallback profile's own pricing, used for
      models the agent's pricing does not list.
  """
  @spec check_runtime_priceable(map(), map(), module(), map(), keyword()) ::
          {:ok, map() | nil} | {:error, {:budget_unpriceable_runtime, map()}}
  def check_runtime_priceable(issue, agent, adapter, adapter_config, opts \\ []) do
    company_id = Map.get(issue, :company_id) || Map.get(agent, :company_id)
    adapter_key = Cympho.Adapters.ModelCompatibility.adapter_key(adapter)

    policy =
      company_id
      |> active_budget_policies()
      |> Enum.find(fn policy ->
        policy.action_on_exceed == "block" and policy_applies_to_runtime?(policy, issue, agent)
      end)

    config = Map.get(agent, :config) || %{}
    runtime_config = Map.get(agent, :runtime_config) || %{}

    agent_config =
      config
      |> Map.merge(runtime_config)
      # Per model: the agent's own rates override the profile's for the same
      # model and leave the profile's rates for other models in place.
      |> Map.put("pricing", merge_pricing(config["pricing"], runtime_config["pricing"]))
      |> fallback_pricing_config(opts)

    pricing =
      Pricing.snapshot(
        agent_config,
        adapter_config["provider"] || adapter_key,
        adapter_config["model"]
      )

    if is_nil(policy) or Pricing.priceable?(adapter, adapter_config, pricing) do
      {:ok, pricing}
    else
      {:error,
       {:budget_unpriceable_runtime,
        %{
          policy_id: policy.id,
          scope: policy.scope,
          scope_id: policy.scope_id,
          period: policy.period,
          budget_limit_usd:
            policy.budget_limit_usd |> Decimal.normalize() |> Decimal.to_string(:normal),
          adapter: adapter_key,
          model: adapter_config["model"],
          reporting: Pricing.usage_reporting(adapter, adapter_config)
        }}}
    end
  end

  @doc """
  The owner-facing reason and remedy for a `:budget_unpriceable_runtime`
  refusal, shared by the orchestrator comment and the readiness check.
  """
  @spec unpriceable_runtime_message(map()) :: String.t()
  def unpriceable_runtime_message(info) do
    "budget policy #{info.policy_id} enforces a #{info.scope} hard stop of " <>
      "#{info.budget_limit_usd} USD (#{info.period}), but the #{info.adapter} runtime" <>
      "#{if info.model, do: " (model #{info.model})"} does not report a USD cost. " <>
      unpriceable_runtime_remedy(info)
  end

  defp unpriceable_runtime_remedy(%{reporting: :tokens, model: model})
       when is_binary(model) and model != "",
       do: "Add pricing for #{model} on the agent's Configuration tab."

  defp unpriceable_runtime_remedy(%{reporting: :tokens}),
    do: "Set an explicit model, then add pricing for it."

  defp unpriceable_runtime_remedy(_info),
    do:
      "This runtime reports no usage; mark the agent flat-rate or switch to a runtime that " <>
        "reports cost or tokens."

  defp fallback_pricing_config(config, opts) do
    if Keyword.get(opts, :fallback?, false) do
      pricing = merge_pricing(opts[:fallback_pricing], config["pricing"])
      config |> Map.delete("billing_mode") |> Map.put("pricing", pricing)
    else
      config
    end
  end

  defp merge_pricing(base, overrides), do: Map.merge(map_or_empty(base), map_or_empty(overrides))

  defp map_or_empty(%{} = map), do: map
  defp map_or_empty(_value), do: %{}

  # Budget Policies

  def list_budget_policies(company_id, opts \\ []) do
    BudgetPolicy
    |> where(company_id: ^company_id)
    |> maybe_filter(:scope, opts[:scope])
    |> maybe_filter(:is_active, opts[:is_active])
    |> order_by(desc: :inserted_at)
    |> Repo.all()
  end

  def get_budget_policy!(id), do: Repo.get!(BudgetPolicy, id)

  def get_budget_policy(id) do
    case Repo.get(BudgetPolicy, id) do
      nil -> {:error, :not_found}
      policy -> {:ok, policy}
    end
  end

  def create_budget_policy(attrs) do
    %BudgetPolicy{}
    |> BudgetPolicy.changeset(attrs)
    |> Repo.insert()
  end

  def update_budget_policy(%BudgetPolicy{} = policy, attrs) do
    policy
    |> BudgetPolicy.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  The company's spending limit the owner can change from Spending: its one
  active company-wide policy, when no UI `Budget` owns it (the setup-time
  limit, `budget_id` nil). `{:error, :ambiguous}` when several company-wide
  policies are active (the lowest one stops agents, so changing one would not
  say where they stop), `{:error, :budget_owned}` when the Budgets UI owns it,
  `{:error, :none}` when there is none.
  """
  def company_limit(company_id) when is_binary(company_id) do
    company_id |> active_company_policies_query() |> Repo.all() |> one_company_limit()
  end

  def company_limit(_company_id), do: {:error, :none}

  @doc """
  B5: a board member changes the company's spending limit (`company_limit/1`)
  to `new_limit_usd`, a positive amount. A raise that the company's governance
  sends to a board vote (`budget_increase`, as `Budgets.update_budget/4`) is
  refused with `:approval_required`. Limit incidents the new amount clears are
  resolved; the company is not resumed (the owner presses Resume agents).
  """
  def update_company_limit(company_id, new_limit_usd, user_id)
      when is_binary(company_id) and is_binary(user_id) do
    with {:ok, limit} <- parse_limit(new_limit_usd),
         :ok <- board_member(user_id, company_id),
         {:ok, {old, updated}} <- change_company_limit(company_id, limit) do
      Logger.info("company spend limit changed",
        company_id: company_id,
        component: "finances",
        user_id: user_id
      )

      _ =
        Cympho.GovernanceAuditLogs.log_action(
          "spending_limit_changed",
          {"user", user_id},
          "Spending limit changed from $#{old} to $#{updated.budget_limit_usd}",
          resource: updated,
          company_id: company_id
        )

      resolve_cleared_limit_incidents(updated)
      _ = OwnerAttention.notify_changed(company_id)
      {:ok, updated}
    end
  end

  def update_company_limit(_company_id, _new_limit_usd, _user_id), do: {:error, :not_board_member}

  defp board_member(user_id, company_id) do
    if Companies.is_board_member?(user_id, company_id), do: :ok, else: {:error, :not_board_member}
  end

  defp change_company_limit(company_id, limit) do
    Repo.transaction(fn ->
      with {:ok, policy} <-
             company_id
             |> active_company_policies_query()
             |> lock("FOR UPDATE")
             |> Repo.all()
             |> one_company_limit(),
           :ok <- limit_raise_allowed(company_id, policy.budget_limit_usd, limit),
           {:ok, updated} <- update_budget_policy(policy, %{budget_limit_usd: limit}) do
        {policy.budget_limit_usd, updated}
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp active_company_policies_query(company_id) do
    from(p in BudgetPolicy,
      where: p.company_id == ^company_id and p.scope == "company" and p.is_active == true
    )
  end

  defp one_company_limit([%BudgetPolicy{budget_id: nil} = policy]), do: {:ok, policy}
  defp one_company_limit([%BudgetPolicy{}]), do: {:error, :budget_owned}
  defp one_company_limit([]), do: {:error, :none}
  defp one_company_limit(_policies), do: {:error, :ambiguous}

  defp limit_raise_allowed(company_id, old, new) do
    company = Repo.get!(Company, company_id)
    threshold = (company.governance_config || %{})["budget_limit_threshold"] || 0

    if Decimal.gt?(new, old) and Decimal.gt?(new, Decimal.new("#{threshold}")) and
         Cympho.BoardApprovals.governance_required?(company, "budget_increase") do
      {:error, :approval_required}
    else
      :ok
    end
  end

  defp parse_limit(value) when is_binary(value) do
    case Decimal.parse(String.trim(value)) do
      {limit, ""} -> parse_limit(limit)
      _ -> {:error, :invalid_limit}
    end
  end

  defp parse_limit(%Decimal{} = limit) do
    if Decimal.gt?(limit, 0) and Decimal.lt?(limit, 1_000_000_000),
      do: {:ok, Decimal.round(limit, 2)},
      else: {:error, :invalid_limit}
  end

  defp parse_limit(_value), do: {:error, :invalid_limit}

  # The new limit clears an open incident only when this window's spend is
  # under it (a warning: under its warning line). resolve_budget_incident/1
  # keeps refusing incidents whose hard stop never finished.
  defp resolve_cleared_limit_incidents(%BudgetPolicy{} = policy) do
    spend = spend_for_scope(policy.company_id, "company", nil, policy.period)

    warn_at =
      Decimal.mult(policy.budget_limit_usd, Decimal.div(policy.warning_threshold_pct, 100))

    policy.company_id
    |> list_budget_incidents(budget_policy_id: policy.id)
    |> Enum.filter(fn
      %{event_type: "budget_exceeded"} -> Decimal.lt?(spend, policy.budget_limit_usd)
      _warning -> Decimal.lt?(spend, warn_at)
    end)
    |> Enum.each(&resolve_budget_incident/1)
  end

  def delete_budget_policy(%BudgetPolicy{} = policy) do
    Repo.delete(policy)
  end

  @doc """
  Sum of `TokenUsage.cost_usd` for a company scope over the rolling period window.

  This is the spend figure runtime budget checks use — not the static
  `budgets.spent_amount` column, which is display-only legacy.
  """
  def spend_for_scope(company_id, scope, scope_id \\ nil, period \\ "monthly")

  def spend_for_scope(nil, _scope, _scope_id, _period), do: Decimal.new("0")

  def spend_for_scope(company_id, scope, scope_id, period)
      when is_binary(company_id) and is_binary(scope) do
    TokenUsage
    |> where(company_id: ^company_id)
    |> where([t], t.inserted_at >= ^period_start(period))
    |> scope_query(%{scope: scope, scope_id: scope_id})
    |> select([t], coalesce(sum(t.cost_usd), 0))
    |> Repo.one()
    |> case do
      %Decimal{} = amount -> amount
      amount when is_integer(amount) -> Decimal.new(amount)
      amount when is_float(amount) -> Decimal.from_float(amount)
      _ -> Decimal.new("0")
    end
  end

  def spend_for_scope(_company_id, _scope, _scope_id, _period), do: Decimal.new("0")

  @doc """
  Token-usage spend for a legacy `Budgets.Budget` row's scope/period.
  """
  def spend_for_budget(%{company_id: company_id, scope_type: scope} = budget)
      when is_binary(company_id) and scope in ~w(company agent project goal issue) do
    scope_id = budget_policy_scope_id(scope, budget)
    period = period_for_budget(budget)
    spend_for_scope(company_id, scope, scope_id, period)
  end

  def spend_for_budget(_budget), do: Decimal.new("0")

  @doc """
  Finds the active runtime `BudgetPolicy` owned by a UI budget.

  Prefers `budget_id` ownership. Falls back only to unowned (`budget_id` nil)
  same-scope policies for pre-ownership legacy rows — never matches a policy
  owned by a different budget (protects onboarding company hard-stop).
  """
  def matching_budget_policy(%{id: budget_id, company_id: company_id} = budget)
      when is_binary(budget_id) and is_binary(company_id) do
    case policy_owned_by_budget(budget_id, company_id, active_only: true) do
      %BudgetPolicy{} = policy -> policy
      nil -> matching_unowned_budget_policy_by_scope(budget)
    end
  end

  def matching_budget_policy(%{company_id: company_id, scope_type: scope} = budget)
      when is_binary(company_id) and scope in ~w(company agent project goal issue) do
    matching_unowned_budget_policy_by_scope(budget)
  end

  def matching_budget_policy(_budget), do: nil

  @doc """
  Inserts or updates the runtime `BudgetPolicy` for a UI budget.

  Ownership is by `budget_id`: sync never claims another budget's policy or an
  unowned onboarding hard-stop. Defaults `action_on_exceed` to `"block"`
  (hard stop). Unchecking hard stop on the form maps to `"warn"`.

  `is_active` stays true for budget status `active` and `exhausted` so runtime
  hard-stop survives spend exhaustion; only cancelled (or delete) deactivates.

  Canonical callers: `Cympho.Budgets` create/update (domain, API controller,
  board-approval executor, LiveView).
  """
  def sync_budget_policy(%{id: budget_id, company_id: company_id, scope_type: scope} = budget)
      when is_binary(budget_id) and is_binary(company_id) and
             scope in ~w(company agent project goal issue) do
    attrs = policy_attrs_from_budget(budget)

    case policy_owned_by_budget(budget_id, company_id, active_only: false) do
      nil ->
        create_budget_policy(attrs)

      %BudgetPolicy{} = policy ->
        update_budget_policy(policy, attrs)
    end
  end

  def sync_budget_policy(_budget), do: {:ok, :skipped}

  @doc """
  Deactivates the runtime policy owned by a deleted UI budget, if any.

  Matches by `budget_id` only — never deactivates unowned onboarding company
  hard-stop policies or a different budget's policy via scope collision.
  """
  def deactivate_budget_policy_for_budget(%{id: budget_id, company_id: company_id})
      when is_binary(budget_id) and is_binary(company_id) do
    case policy_owned_by_budget(budget_id, company_id, active_only: true) do
      nil ->
        {:ok, :skipped}

      %BudgetPolicy{} = policy ->
        update_budget_policy(policy, %{is_active: false})
    end
  end

  def deactivate_budget_policy_for_budget(_budget), do: {:ok, :skipped}

  defp policy_owned_by_budget(budget_id, company_id, opts) do
    query =
      BudgetPolicy
      |> where(budget_id: ^budget_id)
      |> where(company_id: ^company_id)

    query =
      if Keyword.get(opts, :active_only, true) do
        where(query, is_active: true)
      else
        query
      end

    query
    |> order_by([p], desc: p.updated_at, desc: p.inserted_at)
    |> limit(1)
    |> Repo.one()
  end

  defp matching_unowned_budget_policy_by_scope(
         %{company_id: company_id, scope_type: scope} = budget
       )
       when is_binary(company_id) and scope in ~w(company agent project goal issue) do
    scope_id = budget_policy_scope_id(scope, budget)

    BudgetPolicy
    |> where(company_id: ^company_id)
    |> where(scope: ^scope)
    |> where(is_active: true)
    |> where([p], is_nil(p.budget_id))
    |> then(fn query ->
      cond do
        scope == "company" ->
          # Company policies historically stored either nil or company_id.
          where(query, [p], is_nil(p.scope_id) or p.scope_id == ^company_id)

        is_binary(scope_id) ->
          where(query, [p], p.scope_id == ^scope_id)

        true ->
          where(query, [p], false)
      end
    end)
    |> order_by([p], desc: p.updated_at, desc: p.inserted_at)
    |> limit(1)
    |> Repo.one()
  end

  defp matching_unowned_budget_policy_by_scope(_budget), do: nil

  defp policy_attrs_from_budget(budget) do
    scope = budget.scope_type
    hard_stop? = Map.get(budget, :hard_stop) != false
    # Keep hard-stop armed while exhausted: only cancelled/delete deactivate.
    status = Map.get(budget, :status, "active")
    active? = status in ~w(active exhausted)

    warning_pct =
      case Map.get(budget, :threshold_alert_percentage) do
        nil -> Decimal.new("80.0")
        %Decimal{} = pct -> pct
        pct when is_integer(pct) -> Decimal.new(pct)
        pct when is_float(pct) -> Decimal.from_float(pct)
        pct when is_binary(pct) -> Decimal.new(pct)
        _ -> Decimal.new("80.0")
      end

    %{
      company_id: budget.company_id,
      budget_id: Map.get(budget, :id),
      scope: scope,
      scope_id: budget_policy_scope_id(scope, budget),
      period: period_for_budget(budget),
      budget_limit_usd: budget.limit_amount,
      warning_threshold_pct: warning_pct,
      action_on_exceed: if(hard_stop?, do: "block", else: "warn"),
      is_active: active?
    }
  end

  defp budget_policy_scope_id("company", _budget), do: nil

  defp budget_policy_scope_id(_scope, budget) do
    Map.get(budget, :scope_id)
  end

  defp period_for_budget(%{
         period_start: %DateTime{} = start_at,
         period_end: %DateTime{} = end_at
       }) do
    days = DateTime.diff(end_at, start_at, :day)

    cond do
      days <= 1 -> "daily"
      days <= 8 -> "weekly"
      true -> "monthly"
    end
  end

  defp period_for_budget(_budget), do: "monthly"

  # Budget Incidents

  def list_budget_incidents(company_id, opts \\ []) do
    BudgetIncident
    |> where(company_id: ^company_id)
    |> maybe_filter(:budget_policy_id, opts[:budget_policy_id])
    |> maybe_filter(:event_type, opts[:event_type])
    |> where([i], is_nil(i.resolved_at))
    |> order_by(desc: :inserted_at)
    |> Repo.all()
  end

  def get_budget_incident!(id), do: Repo.get!(BudgetIncident, id)

  @doc """
  Marks a budget incident resolved for the Needs-you queue.

  Fail-closed for hard-stop enforcement that never finished: dismissing
  an incomplete incident would hide residual runtime stops while agents
  remain paused. Raise the limit (and let enforcement complete) first.
  """
  def resolve_budget_incident(%BudgetIncident{enforcement_status: @incomplete_enforcement}) do
    {:error, :enforcement_incomplete}
  end

  def resolve_budget_incident(%BudgetIncident{} = incident) do
    case incident
         |> BudgetIncident.resolve_changeset(%{resolved_at: DateTime.utc_now()})
         |> Repo.update() do
      {:ok, resolved} = ok ->
        _ = OwnerAttention.notify_changed(resolved.company_id)
        ok

      error ->
        error
    end
  end

  @doc """
  Re-runs hard-stop cleanup for budget incidents whose enforcement never finished.

  Called from the heartbeat watchdog (including soon after boot). Steps are
  idempotent: stop/cancel/pause can be re-applied until the scoped runtime is
  quiet, then the incident is marked complete.
  """
  @spec recover_incomplete_hard_stops() :: non_neg_integer()
  def recover_incomplete_hard_stops do
    incomplete_hard_stop_incidents()
    |> Enum.reduce(0, fn incident, count ->
      case recover_incident_hard_stop(incident) do
        :completed -> count + 1
        _other -> count
      end
    end)
  end

  # Finance Events

  def list_finance_events(company_id, opts \\ []) do
    FinanceEvent
    |> where(company_id: ^company_id)
    |> maybe_filter(:event_type, opts[:event_type])
    |> order_by(desc: :inserted_at)
    |> maybe_paginate(opts)
    |> Repo.all()
  end

  def get_finance_event!(id), do: Repo.get!(FinanceEvent, id)

  def create_finance_event(attrs) do
    %FinanceEvent{}
    |> FinanceEvent.changeset(attrs)
    |> Repo.insert()
  end

  # Billers

  def list_billers(company_id, opts \\ []) do
    Biller
    |> where(company_id: ^company_id)
    |> maybe_filter(:is_active, opts[:is_active])
    |> order_by(desc: :inserted_at)
    |> Repo.all()
  end

  def get_biller!(id), do: Repo.get!(Biller, id)

  def get_biller(id) do
    case Repo.get(Biller, id) do
      nil -> {:error, :not_found}
      biller -> {:ok, biller}
    end
  end

  def create_biller(attrs) do
    %Biller{}
    |> Biller.changeset(attrs)
    |> Repo.insert()
  end

  def update_biller(%Biller{} = biller, attrs) do
    biller
    |> Biller.changeset(attrs)
    |> Repo.update()
  end

  def delete_biller(%Biller{} = biller) do
    Repo.delete(biller)
  end

  # Work Products

  def list_work_products(issue_id) do
    WorkProduct
    |> where(issue_id: ^issue_id)
    |> order_by(asc: :inserted_at)
    |> Repo.all()
  end

  def get_work_product!(id), do: Repo.get!(WorkProduct, id)

  def create_work_product(attrs) do
    %WorkProduct{}
    |> WorkProduct.changeset(attrs)
    |> Repo.insert()
  end

  def delete_work_product(%WorkProduct{} = work_product) do
    Repo.delete(work_product)
  end

  # Private helpers

  defp maybe_filter(query, _field, nil), do: query

  defp maybe_filter(query, field, value), do: where(query, [t], field(t, ^field) == ^value)

  defp maybe_paginate(query, opts) do
    limit = Keyword.get(opts, :limit, 50)
    offset = Keyword.get(opts, :offset, 0)
    query |> limit(^limit) |> offset(^offset)
  end

  defp filter_by_period(query, "daily", from, _to) when not is_nil(from) do
    where(query, [t], t.inserted_at >= ^from)
  end

  defp filter_by_period(query, "weekly", from, _to) when not is_nil(from) do
    where(query, [t], t.inserted_at >= ^from)
  end

  defp filter_by_period(query, "monthly", from, _to) when not is_nil(from) do
    where(query, [t], t.inserted_at >= ^from)
  end

  defp filter_by_period(query, _period, _from, _to), do: query

  defp check_budget_thresholds(%TokenUsage{} = token_usage) do
    token_usage.company_id
    |> active_budget_policies()
    |> Enum.filter(&policy_applies_to_usage?(&1, token_usage))
    |> Enum.reduce_while(
      {:ok, %{blocked_policies: [], incidents: []}},
      fn policy, {:ok, evaluation} ->
        # The policy lock serializes spend aggregation and incident creation
        # for concurrent provider callbacks in the same scope.
        locked_policy =
          from(p in BudgetPolicy, where: p.id == ^policy.id, lock: "FOR UPDATE")
          |> Repo.one!()

        case check_policy_threshold(locked_policy, token_usage) do
          {:ok, %{blocked?: blocked?, incident: incident, spend: spend}} ->
            evaluation =
              evaluation
              |> maybe_add_incident(incident)
              |> maybe_add_blocked_policy(blocked?, locked_policy, spend, incident)

            {:cont, {:ok, evaluation}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end
    )
  end

  defp check_policy_threshold(policy, token_usage) do
    current_spend = policy_spend(policy)

    threshold_pct =
      Decimal.mult(
        Decimal.new(100),
        Decimal.div(current_spend, policy.budget_limit_usd)
      )

    cond do
      not Decimal.lt?(current_spend, policy.budget_limit_usd) ->
        with {:ok, incident} <-
               ensure_incident(
                 policy,
                 token_usage,
                 "budget_exceeded",
                 current_spend,
                 threshold_pct
               ) do
          {:ok,
           %{
             blocked?: policy.action_on_exceed == "block",
             incident: incident,
             spend: current_spend
           }}
        end

      Decimal.gt?(threshold_pct, policy.warning_threshold_pct) ->
        with {:ok, incident} <-
               ensure_incident(policy, token_usage, "warning", current_spend, threshold_pct) do
          {:ok, %{blocked?: false, incident: incident, spend: current_spend}}
        end

      true ->
        {:ok, %{blocked?: false, incident: nil, spend: current_spend}}
    end
  end

  defp ensure_incident(policy, token_usage, event_type, spend, threshold_pct) do
    existing =
      Repo.one(
        from i in BudgetIncident,
          where:
            i.budget_policy_id == ^policy.id and i.event_type == ^event_type and
              is_nil(i.resolved_at),
          order_by: [desc: i.inserted_at],
          limit: 1
      )

    if existing do
      {:ok, existing}
    else
      case %BudgetIncident{}
           |> BudgetIncident.changeset(%{
             budget_policy_id: policy.id,
             company_id: token_usage.company_id,
             event_type: event_type,
             spend_usd: spend,
             budget_limit_usd: policy.budget_limit_usd,
             threshold_pct: threshold_pct,
             enforcement_status: enforcement_status_for(event_type, policy),
             metadata: %{
               "token_usage_id" => token_usage.id,
               "scope" => policy.scope,
               "scope_id" => policy.scope_id,
               "action_on_exceed" => policy.action_on_exceed
             }
           })
           |> Repo.insert() do
        {:ok, incident} = ok ->
          # OwnerAttention badges/lists source unresolved budget incidents; notify
          # so Simple Needs-you / nav badges refresh without a full reload.
          _ = OwnerAttention.notify_changed(incident.company_id)
          notify_spend_threshold(policy, incident)
          ok

        error ->
          error
      end
    end
  end

  # B6 "Spending reaches 80% or 100% of the limit": the company-wide limit only.
  defp notify_spend_threshold(%BudgetPolicy{scope: "company"}, %BudgetIncident{} = incident)
       when incident.event_type in ["warning", "budget_exceeded"] do
    Cympho.Notifications.Dispatcher.notify_company_opt_in(
      incident.company_id,
      "spend_threshold",
      fn ->
        subject =
          if incident.event_type == "budget_exceeded",
            do: "Spending reached the limit",
            else: "Spending reached #{Decimal.round(incident.threshold_pct, 0)}% of the limit"

        {subject,
         "$#{Decimal.round(incident.spend_usd, 2)} of the $#{Decimal.round(incident.budget_limit_usd, 2)} limit.",
         %{budget_incident_id: incident.id}}
      end
    )
  end

  defp notify_spend_threshold(_policy, _incident), do: :ok

  defp enforcement_status_for("budget_exceeded", %BudgetPolicy{action_on_exceed: "block"}),
    do: @incomplete_enforcement

  defp enforcement_status_for(_event_type, _policy), do: @not_applicable_enforcement

  defp maybe_add_incident(evaluation, nil), do: evaluation

  defp maybe_add_incident(evaluation, incident),
    do: Map.update!(evaluation, :incidents, &[incident | &1])

  defp existing_heartbeat_run_usage(attrs, changeset) do
    duplicate_run? =
      Enum.any?(changeset.errors, fn
        {:heartbeat_run_id, {_message, opts}} -> opts[:constraint] == :unique
        _error -> false
      end)

    if duplicate_run?, do: existing_heartbeat_run_usage(attrs)
  end

  defp existing_heartbeat_run_usage(attrs) do
    heartbeat_run_id = Map.get(attrs, :heartbeat_run_id) || Map.get(attrs, "heartbeat_run_id")
    company_id = Map.get(attrs, :company_id) || Map.get(attrs, "company_id")

    if is_binary(heartbeat_run_id) and is_binary(company_id) do
      Repo.get_by(TokenUsage, heartbeat_run_id: heartbeat_run_id, company_id: company_id)
    end
  end

  defp validate_heartbeat_run_scope(attrs) do
    case Map.get(attrs, :heartbeat_run_id) || Map.get(attrs, "heartbeat_run_id") do
      nil ->
        :ok

      heartbeat_run_id when is_binary(heartbeat_run_id) ->
        case Repo.get(Run, heartbeat_run_id) do
          %Run{} = run -> validate_usage_run_ids(attrs, run)
          nil -> {:error, :heartbeat_run_not_found}
        end

      _heartbeat_run_id ->
        {:error, :heartbeat_run_not_found}
    end
  end

  defp validate_usage_run_ids(attrs, %Run{} = run) do
    company_id = Map.get(attrs, :company_id) || Map.get(attrs, "company_id")
    agent_id = Map.get(attrs, :agent_id) || Map.get(attrs, "agent_id")
    issue_id = Map.get(attrs, :issue_id) || Map.get(attrs, "issue_id")
    project_id = Map.get(attrs, :project_id) || Map.get(attrs, "project_id")
    goal_id = Map.get(attrs, :goal_id) || Map.get(attrs, "goal_id")
    issue = if is_binary(run.issue_id), do: Repo.get(Issue, run.issue_id)

    case issue do
      %Issue{} = issue ->
        expected_company_id = issue.company_id || run.company_id

        if company_id == expected_company_id and
             agent_id == run.agent_id and
             issue_id == run.issue_id and
             project_id == issue.project_id and
             goal_id == issue.goal_id do
          :ok
        else
          {:error, :heartbeat_run_scope_mismatch}
        end

      nil ->
        if is_nil(run.issue_id) and company_id == run.company_id and agent_id == run.agent_id and
             is_nil(issue_id) and is_nil(project_id) and is_nil(goal_id) do
          :ok
        else
          {:error, :heartbeat_run_scope_mismatch}
        end
    end
  end

  defp maybe_add_blocked_policy(evaluation, false, _policy, _spend, _incident), do: evaluation

  defp maybe_add_blocked_policy(evaluation, true, policy, spend, incident) do
    Map.update!(
      evaluation,
      :blocked_policies,
      &[%{policy: policy, spend: spend, incident: incident} | &1]
    )
  end

  defp enforce_hard_stops(blocked_policies) do
    blocked_policies
    |> Enum.uniq_by(& &1.policy.id)
    |> Enum.sort_by(&hard_stop_order/1)
    |> Enum.each(&safely_enforce_hard_stop/1)
  end

  defp incomplete_hard_stop_incidents do
    from(i in BudgetIncident,
      join: p in assoc(i, :budget_policy),
      where:
        i.enforcement_status == ^@incomplete_enforcement and is_nil(i.resolved_at) and
          i.event_type == "budget_exceeded",
      preload: [budget_policy: p],
      order_by: [asc: i.inserted_at]
    )
    |> Repo.all()
  end

  defp recover_incident_hard_stop(
         %BudgetIncident{budget_policy: %BudgetPolicy{} = policy} = incident
       ) do
    spend = incident.spend_usd || policy_spend(policy)

    case safely_enforce_hard_stop(%{policy: policy, spend: spend, incident: incident}) do
      :completed -> :completed
      _other -> :incomplete
    end
  end

  defp recover_incident_hard_stop(%BudgetIncident{} = incident) do
    Logger.error("Finances: incomplete hard-stop incident missing policy",
      budget_incident_id: incident.id,
      budget_policy_id: incident.budget_policy_id,
      company_id: incident.company_id
    )

    :incomplete
  end

  # Stop issue-level work before pausing agents, and pause the whole company
  # last. Dispatcher cleanup can idle an assignee, so this ordering preserves
  # the strongest final pause when one usage crosses multiple policies.
  defp hard_stop_order(%{policy: %BudgetPolicy{scope: scope}})
       when scope in ["issue", "project", "goal"],
       do: 0

  defp hard_stop_order(%{policy: %BudgetPolicy{scope: "agent"}}), do: 1
  defp hard_stop_order(%{policy: %BudgetPolicy{scope: "company"}}), do: 2
  defp hard_stop_order(_blocked), do: 3

  defp safely_enforce_hard_stop(%{policy: %BudgetPolicy{} = policy} = blocked) do
    incident = Map.get(blocked, :incident)

    # Always attempt cleanup; individual steps are idempotent. Completion is
    # decided by scope_quiet?/1 so a partial step failure that still left the
    # scope silent (e.g. cancel succeeded after stop_issue raised) can settle.
    try do
      _ = enforce_hard_stop(blocked)
    rescue
      error ->
        log_hard_stop_failure(policy, :enforcement, error, __STACKTRACE__)
    catch
      kind, reason ->
        log_hard_stop_failure(policy, :enforcement, {kind, reason}, __STACKTRACE__)
    end

    if scope_quiet?(policy) do
      case mark_enforcement_complete(incident) do
        {:ok, _} -> :completed
        :ok -> :completed
        _error -> :incomplete
      end
    else
      :incomplete
    end
  end

  defp enforce_hard_stop(
         %{
           policy:
             %BudgetPolicy{scope: "agent", scope_id: agent_id, company_id: company_id} = policy
         } = blocked
       )
       when is_binary(agent_id) do
    reason =
      "Budget hard stop #{policy.id}: agent spend #{Decimal.to_string(blocked.spend)} USD exceeded #{Decimal.to_string(policy.budget_limit_usd)} USD. Raise or resolve the budget before resuming."

    case Agents.get_agent(agent_id) do
      {:ok, %{company_id: ^company_id}} ->
        issue_results =
          active_agent_issue_ids(company_id, agent_id)
          |> Enum.map(fn issue_id ->
            run_hard_stop_step(policy, :stop_agent_runtime, fn ->
              Dispatcher.stop_issue(issue_id, reason)
            end)
          end)

        # Keep exact agent-run cleanup independent from dispatcher/orchestrator
        # shutdown so a partial stop cannot leave a provider turn alive.
        step_results = [
          run_hard_stop_step(policy, :cancel_agent_runs, fn ->
            HeartbeatEngine.cancel_active_runs_for_agent(company_id, agent_id, reason)
          end),
          run_hard_stop_step(policy, :cancel_agent_wakes, fn ->
            Wakes.cancel_agent_wakes(agent_id, reason)
          end),
          run_hard_stop_step(policy, :pause_agent, fn -> Agents.pause_agent(agent_id, reason) end)
        ]

        reduce_step_results(issue_results ++ step_results)

      {:ok, _other_company_agent} ->
        log_hard_stop_failure(policy, :load_agent, :company_mismatch)
        :error

      {:error, reason} ->
        log_hard_stop_failure(policy, :load_agent, reason)
        :error
    end
  end

  defp enforce_hard_stop(
         %{policy: %BudgetPolicy{scope: "company", company_id: company_id} = policy} = blocked
       ) do
    reason = hard_stop_reason(policy, blocked.spend)

    reduce_step_results([
      run_hard_stop_step(policy, :stop_company_runtime, fn ->
        case Repo.get(Company, company_id) do
          %Company{} = company -> Companies.stop_company_runtime(company, reason)
          nil -> {:error, :company_not_found}
        end
      end),
      # Companies.stop_company_runtime/2 already delegates here. A second
      # idempotent attempt gives a transient/partial dispatcher failure one more
      # chance without coupling it to the durable company pause update.
      run_hard_stop_step(policy, :confirm_company_runtime_stopped, fn ->
        Dispatcher.stop_company(company_id, reason)
      end),
      # Keep wake cleanup independent from the company status update/dispatcher
      # stop so a partial runtime-control failure cannot leave queued work alive.
      run_hard_stop_step(policy, :cancel_company_wakes, fn ->
        Wakes.cancel_company_wakes(company_id, reason)
      end)
    ])
  end

  defp enforce_hard_stop(
         %{policy: %BudgetPolicy{scope: "issue", scope_id: issue_id} = policy} = blocked
       )
       when is_binary(issue_id) do
    reason = hard_stop_reason(policy, blocked.spend)

    case scoped_issue(policy.company_id, issue_id) do
      %Issue{} = issue ->
        pause_result =
          run_hard_stop_step(policy, :pause_issue_runtime, fn ->
            Issues.pause_issue_runtime(issue, reason: reason)
          end)

        reduce_step_results([pause_result, stop_issue_runtime(policy, issue_id, reason)])

      nil ->
        log_hard_stop_failure(policy, :load_issue, :issue_not_found)
        :error
    end
  end

  defp enforce_hard_stop(
         %{policy: %BudgetPolicy{scope: scope, scope_id: scope_id} = policy} = blocked
       )
       when scope in ["project", "goal"] and is_binary(scope_id) do
    reason = hard_stop_reason(policy, blocked.spend)

    policy
    |> open_scope_issue_ids()
    |> Enum.map(&stop_issue_runtime(policy, &1, reason))
    |> reduce_step_results()
  end

  defp enforce_hard_stop(%{policy: %BudgetPolicy{} = policy}) do
    Logger.error("Finances: hard stop committed but policy scope cannot be enforced",
      budget_policy_id: policy.id,
      company_id: policy.company_id,
      scope: policy.scope,
      scope_id: policy.scope_id
    )

    :error
  end

  defp stop_issue_runtime(policy, issue_id, reason) do
    reduce_step_results([
      run_hard_stop_step(policy, :stop_issue_runtime, fn ->
        Dispatcher.stop_issue(issue_id, reason)
      end),
      # Keep run cancellation independent from orchestrator/checkout cleanup.
      # It is idempotent after a successful Dispatcher.stop_issue/2 and remains
      # effective if that broader stop fails partway through.
      run_hard_stop_step(policy, :cancel_issue_runs, fn ->
        HeartbeatEngine.cancel_active_runs_for_issue(issue_id, reason)
      end),
      run_hard_stop_step(policy, :cancel_issue_wakes, fn ->
        Wakes.cancel_issue_wakes(issue_id, reason)
      end)
    ])
  end

  defp reduce_step_results(results) do
    if Enum.all?(results, &(&1 == :ok)), do: :ok, else: :error
  end

  defp scoped_issue(company_id, issue_id) do
    Repo.one(from i in Issue, where: i.company_id == ^company_id and i.id == ^issue_id)
  end

  defp active_agent_issue_ids(company_id, agent_id) do
    Issue
    |> where([i], i.company_id == ^company_id)
    |> where([i], i.assignee_id == ^agent_id and i.status == :in_progress)
    |> select([i], i.id)
    |> Repo.all()
  end

  defp open_scope_issue_ids(%BudgetPolicy{
         company_id: company_id,
         scope: scope,
         scope_id: scope_id
       }) do
    scope_field = String.to_existing_atom("#{scope}_id")

    Issue
    |> where([i], i.company_id == ^company_id)
    |> where([i], field(i, ^scope_field) == ^scope_id)
    |> where([i], i.status not in [:done, :cancelled])
    |> select([i], i.id)
    |> Repo.all()
  end

  defp run_hard_stop_step(%BudgetPolicy{} = policy, step, callback) do
    case callback.() do
      :ok ->
        :ok

      {:ok, _updated, %{errors: errors}} when is_list(errors) and errors != [] ->
        log_hard_stop_failure(policy, step, {:partial_failure, errors})
        :error

      {:ok, _updated, _result} ->
        :ok

      {:ok, %{errors: errors}} when is_list(errors) and errors != [] ->
        log_hard_stop_failure(policy, step, {:partial_failure, errors})
        :error

      {:ok, _result} ->
        :ok

      {:error, reason} ->
        log_hard_stop_failure(policy, step, reason)
        :error

      other ->
        log_hard_stop_failure(policy, step, {:unexpected_result, other})
        :error
    end
  rescue
    error ->
      log_hard_stop_failure(policy, step, error, __STACKTRACE__)
      :error
  catch
    kind, reason ->
      log_hard_stop_failure(policy, step, {kind, reason}, __STACKTRACE__)
      :error
  end

  defp mark_enforcement_complete(nil), do: :ok

  defp mark_enforcement_complete(
         %BudgetIncident{enforcement_status: @complete_enforcement} = incident
       ),
       do: {:ok, incident}

  defp mark_enforcement_complete(%BudgetIncident{} = incident) do
    incident
    |> BudgetIncident.enforcement_changeset(%{enforcement_status: @complete_enforcement})
    |> Repo.update()
  end

  defp scope_quiet?(%BudgetPolicy{scope: "company", company_id: company_id}) do
    company_paused?(company_id) and not company_has_active_runs?(company_id) and
      not company_has_active_wakes?(company_id)
  end

  defp scope_quiet?(%BudgetPolicy{scope: "agent", scope_id: agent_id, company_id: company_id})
       when is_binary(agent_id) do
    agent_paused?(agent_id, company_id) and not agent_has_active_runs?(company_id, agent_id) and
      not agent_has_active_wakes?(agent_id)
  end

  defp scope_quiet?(%BudgetPolicy{scope: "issue", scope_id: issue_id, company_id: company_id})
       when is_binary(issue_id) do
    not issue_has_active_runs?(company_id, issue_id) and not issue_has_active_wakes?(issue_id)
  end

  defp scope_quiet?(
         %BudgetPolicy{scope: scope, scope_id: scope_id, company_id: company_id} = policy
       )
       when scope in ["project", "goal"] and is_binary(scope_id) do
    issue_ids = open_scope_issue_ids(policy)

    not scope_has_active_runs?(company_id, issue_ids) and
      not scope_has_active_wakes?(issue_ids)
  end

  defp scope_quiet?(_policy), do: false

  defp company_paused?(company_id) do
    case Repo.get(Company, company_id) do
      %Company{status: "paused"} -> true
      _other -> false
    end
  end

  defp agent_paused?(agent_id, company_id) do
    case Agents.get_agent(agent_id) do
      {:ok, %{company_id: ^company_id, status: :paused}} -> true
      _other -> false
    end
  end

  defp company_has_active_runs?(company_id) do
    Repo.exists?(
      from r in Run,
        where: r.company_id == ^company_id and r.status in ^@active_run_statuses
    )
  end

  defp company_has_active_wakes?(company_id) do
    Repo.exists?(
      from w in AgentWake,
        join: a in assoc(w, :agent),
        where: a.company_id == ^company_id and w.status in ^@active_wake_statuses
    )
  end

  defp agent_has_active_runs?(company_id, agent_id) do
    Repo.exists?(
      from r in Run,
        where:
          r.company_id == ^company_id and r.agent_id == ^agent_id and
            r.status in ^@active_run_statuses
    )
  end

  defp agent_has_active_wakes?(agent_id) do
    Repo.exists?(
      from w in AgentWake,
        where: w.agent_id == ^agent_id and w.status in ^@active_wake_statuses
    )
  end

  defp issue_has_active_runs?(company_id, issue_id) do
    Repo.exists?(
      from r in Run,
        where:
          r.company_id == ^company_id and r.issue_id == ^issue_id and
            r.status in ^@active_run_statuses
    )
  end

  defp issue_has_active_wakes?(issue_id) do
    Repo.exists?(
      from w in AgentWake,
        where: w.issue_id == ^issue_id and w.status in ^@active_wake_statuses
    )
  end

  defp scope_has_active_runs?(_company_id, []), do: false

  defp scope_has_active_runs?(company_id, issue_ids) do
    Repo.exists?(
      from r in Run,
        where:
          r.company_id == ^company_id and r.issue_id in ^issue_ids and
            r.status in ^@active_run_statuses
    )
  end

  defp scope_has_active_wakes?([]), do: false

  defp scope_has_active_wakes?(issue_ids) do
    Repo.exists?(
      from w in AgentWake,
        where: w.issue_id in ^issue_ids and w.status in ^@active_wake_statuses
    )
  end

  defp log_hard_stop_failure(policy, step, error, stacktrace \\ []) do
    Logger.error("Finances: budget hard-stop cleanup failed",
      budget_policy_id: policy.id,
      company_id: policy.company_id,
      scope: policy.scope,
      scope_id: policy.scope_id,
      step: step,
      error: Exception.format(:error, error, stacktrace)
    )
  end

  defp hard_stop_reason(policy, spend) do
    "Budget hard stop #{policy.id}: #{policy.scope} spend #{Decimal.to_string(spend)} USD reached #{Decimal.to_string(policy.budget_limit_usd)} USD. Raise or resolve the budget before resuming."
  end

  defp active_budget_policies(nil), do: []

  defp active_budget_policies(company_id) do
    BudgetPolicy
    |> where(company_id: ^company_id)
    |> where(is_active: true)
    |> Repo.all()
  end

  defp policy_applies_to_usage?(%BudgetPolicy{scope: "company"}, _token_usage), do: true

  defp policy_applies_to_usage?(%BudgetPolicy{scope: scope, scope_id: scope_id}, token_usage)
       when scope in ["agent", "project", "goal", "issue"] and is_binary(scope_id) do
    Map.get(token_usage, String.to_existing_atom("#{scope}_id")) == scope_id
  end

  defp policy_applies_to_usage?(_policy, _token_usage), do: false

  defp policy_applies_to_runtime?(%BudgetPolicy{scope: "company"}, _issue, _agent), do: true

  defp policy_applies_to_runtime?(
         %BudgetPolicy{scope: "agent", scope_id: scope_id},
         _issue,
         agent
       ),
       do: scope_id == Map.get(agent, :id)

  defp policy_applies_to_runtime?(
         %BudgetPolicy{scope: "project", scope_id: scope_id},
         issue,
         _agent
       ),
       do: scope_id == Map.get(issue, :project_id)

  defp policy_applies_to_runtime?(
         %BudgetPolicy{scope: "goal", scope_id: scope_id},
         issue,
         _agent
       ),
       do: scope_id == Map.get(issue, :goal_id)

  defp policy_applies_to_runtime?(
         %BudgetPolicy{scope: "issue", scope_id: scope_id},
         issue,
         _agent
       ),
       do: scope_id == Map.get(issue, :id)

  defp policy_applies_to_runtime?(_policy, _issue, _agent), do: false

  defp budget_exhausted?(%BudgetPolicy{} = policy),
    do: not Decimal.lt?(policy_spend(policy), policy.budget_limit_usd)

  defp policy_spend(%BudgetPolicy{} = policy) do
    TokenUsage
    |> where(company_id: ^policy.company_id)
    |> where([t], t.inserted_at >= ^period_start(policy.period))
    |> scope_query(policy)
    |> select([t], coalesce(sum(t.cost_usd), 0))
    |> Repo.one()
  end

  defp period_start("daily"), do: DateTime.utc_now() |> DateTime.add(-86400, :second)
  defp period_start("weekly"), do: DateTime.utc_now() |> DateTime.add(-604_800, :second)
  defp period_start("monthly"), do: DateTime.utc_now() |> DateTime.add(-2_592_000, :second)
  defp period_start("yearly"), do: DateTime.utc_now() |> DateTime.add(-31_536_000, :second)
  defp period_start(_), do: DateTime.utc_now() |> DateTime.add(-2_592_000, :second)

  defp scope_query(query, %{scope: "company"}), do: query

  defp scope_query(query, %{scope: scope, scope_id: scope_id}) when not is_nil(scope_id) do
    field_atom = String.to_existing_atom("#{scope}_id")
    where(query, [t], field(t, ^field_atom) == ^scope_id)
  end

  defp scope_query(query, _), do: query
end
