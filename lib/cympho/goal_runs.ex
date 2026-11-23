defmodule Cympho.GoalRuns do
  @moduledoc """
  Hands-off goal runs: one `goal_runs` row per attempt at one goal.

  A company with no `goal_runs` row takes none of the run paths. An ended,
  unacknowledged run still controls the gate and eligible cleanup. After the
  insert, every write is one `update_all` on the run id that sets only its own
  fields and names the status it expects, so a stale struct never overwrites a
  status another process just wrote.

  Lifecycle writes broadcast `{:goal_run_changed, run_id}` on
  `"company:<company_id>:goal_runs"` and write one `audit_events` row. Writes
  that can run inside the CEO's action batch (`finish/3`, `record_seed/2`)
  defer every outside effect until the batch commits.
  """

  import Ecto.Query, warn: false

  alias Cympho.Agents
  alias Cympho.Agents.Agent
  alias Cympho.Comments.Comment
  alias Cympho.Costs
  alias Cympho.Finances.TokenUsage
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.Goals.Goal
  alias Cympho.HeartbeatEngine
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues.Issue
  alias Cympho.Repo

  @open_statuses [:running, :paused]
  @checks_late_seconds 15 * 60
  @memory_denial_max_age_ms 600_000
  @planning_origin "backlog_planner"
  @update_max_chars 280
  @task_statuses [:backlog, :todo, :in_progress, :in_review, :blocked, :done, :cancelled]

  # ── Lookups ──

  @doc "The company's open run (running or paused), or nil. Option `preload:`."
  def active_run(company_id, opts \\ [])

  def active_run(company_id, opts) when is_binary(company_id) do
    from(r in GoalRun,
      where: r.company_id == ^company_id and r.status in ^@open_statuses,
      limit: 1
    )
    |> Repo.one()
    |> maybe_preload(opts)
  end

  def active_run(_company_id, _opts), do: nil

  @doc "The company's open run when it is running, else nil."
  def running_run(company_id) when is_binary(company_id) do
    from(r in GoalRun,
      where: r.company_id == ^company_id and r.status == ^:running,
      limit: 1
    )
    |> Repo.one()
  end

  def running_run(_company_id), do: nil

  @doc "The goal's newest run (started_at, inserted_at, both descending), or nil."
  def latest_run(goal_id, opts \\ [])

  def latest_run(goal_id, opts) when is_binary(goal_id) do
    from(r in GoalRun,
      where: r.goal_id == ^goal_id,
      order_by: [desc: r.started_at, desc: r.inserted_at],
      limit: 1
    )
    |> Repo.one()
    |> maybe_preload(opts)
  end

  def latest_run(_goal_id, _opts), do: nil

  @doc "Ended runs the owner has not acknowledged, newest end first, goal preloaded."
  def ended_unacknowledged(company_id) when is_binary(company_id) do
    from(r in GoalRun,
      where: r.company_id == ^company_id and r.status == ^:ended and is_nil(r.acknowledged_at),
      order_by: [desc: r.ended_at, desc: r.inserted_at],
      preload: [:goal]
    )
    |> Repo.all()
  end

  def ended_unacknowledged(_company_id), do: []

  @doc """
  The seat cap for the company: `max_agents` of its newest run while that run
  is open, or ended and not yet acknowledged. nil otherwise.
  """
  def seat_cap(company_id) when is_binary(company_id) do
    from(r in GoalRun,
      where: r.company_id == ^company_id,
      order_by: [desc: r.started_at, desc: r.inserted_at],
      limit: 1
    )
    |> Repo.one()
    |> case do
      %GoalRun{status: status, max_agents: cap} when status in @open_statuses -> cap
      %GoalRun{status: :ended, acknowledged_at: nil, max_agents: cap} -> cap
      _ -> nil
    end
  end

  def seat_cap(_company_id), do: nil

  @doc "`max_agents` of every running run, keyed by company id. One query."
  def running_max_agents do
    from(r in GoalRun, where: r.status == ^:running, select: {r.company_id, r.max_agents})
    |> Repo.all()
    |> Map.new()
  end

  @doc "True when an open run's limit checks (`last_ticked_at`, else `started_at`) are over 15 minutes old."
  def checks_late?(%GoalRun{} = run, now \\ DateTime.utc_now()) do
    run.status in @open_statuses and
      DateTime.diff(now, run.last_ticked_at || run.started_at) > @checks_late_seconds
  end

  @doc "True when a `RuntimeAdmission.snapshot/0` map shows a memory denial under 10 minutes old."
  def memory_denied?(%{last_denial_reason: reason, last_denial_age_ms: age})
      when reason in [:host_memory_low, :host_memory_unknown] and is_integer(age) and
             age <= @memory_denial_max_age_ms,
      do: true

  def memory_denied?(_snapshot), do: false

  @doc "Subscribes the caller to `{:goal_run_changed, run_id}` for one company."
  def subscribe(company_id) when is_binary(company_id) do
    Phoenix.PubSub.subscribe(Cympho.PubSub, "company:#{company_id}:goal_runs")
  end

  def subscribe(_company_id), do: :ok

  @doc """
  Returns `{:ok, ceo}` for the company's oldest live CEO (`role == :ceo`, not
  terminated or pending approval by `status` or `governance_status`), or
  `{:error, :not_found}`.
  """
  def ceo(company_id) when is_binary(company_id) do
    from(a in Agent,
      where:
        a.company_id == ^company_id and
          a.role == ^:ceo and
          a.status not in ^[:terminated, :pending_approval] and
          coalesce(a.governance_status, "active") not in ["terminated", "pending_approval"],
      order_by: [asc: a.inserted_at, asc: a.id],
      limit: 1
    )
    |> Repo.one()
    |> case do
      nil -> {:error, :not_found}
      agent -> {:ok, agent}
    end
  end

  def ceo(_company_id), do: {:error, :not_found}

  @doc """
  What the run has used: goal spend (`token_usages` of the goal since
  `started_at`), goal agent runs since `started_at`, and seats filled now.
  """
  def usage(%GoalRun{} = run) do
    spent =
      from(tu in TokenUsage,
        where:
          tu.company_id == ^run.company_id and tu.goal_id == ^run.goal_id and
            tu.inserted_at >= ^run.started_at,
        select: sum(tu.cost_usd)
      )
      |> Repo.one()

    %{
      spent: spent || Decimal.new("0"),
      runs: HeartbeatEngine.count_goal_runs_since(run.goal_id, run.started_at),
      seats: seats_filled(run.company_id)
    }
  end

  @doc "Agents other than the CEO that are not terminated (either field) and not temporary."
  def seats_filled(company_id) when is_binary(company_id) do
    company_id
    |> Agents.list_agents_by_company()
    |> Enum.count(&seat?/1)
  end

  def seats_filled(_company_id), do: 0

  @doc "Goal work by status (the run's planning tasks left out), plus `:open`."
  def task_counts(goal_id) when is_binary(goal_id) do
    counts =
      from(i in Issue,
        join: g in Goal,
        on: g.id == i.goal_id,
        where: g.id == ^goal_id and i.company_id == g.company_id,
        where: is_nil(i.origin_type) or i.origin_type != ^@planning_origin,
        group_by: i.status,
        select: {i.status, count(i.id)}
      )
      |> Repo.all()
      |> Map.new()

    by_status = Map.new(@task_statuses, &{&1, Map.get(counts, &1, 0)})

    open =
      by_status.backlog + by_status.todo + by_status.in_progress + by_status.in_review +
        by_status.blocked

    Map.put(by_status, :open, open)
  end

  @doc "The goal's initiatives (goal work with no parent), newest first, assignee preloaded."
  def recent_initiatives(goal_id, limit)
      when is_binary(goal_id) and is_integer(limit) and limit > 0 do
    from(i in Issue,
      join: g in Goal,
      on: g.id == i.goal_id,
      where: g.id == ^goal_id and i.company_id == g.company_id and is_nil(i.parent_id),
      where: is_nil(i.origin_type) or i.origin_type != ^@planning_origin,
      order_by: [desc: i.inserted_at, desc: i.id],
      limit: ^limit,
      preload: [:assignee]
    )
    |> Repo.all()
  end

  @doc """
  The company's own spending limit over its window, read as the rail reads it
  (`Costs.spend_period/1`, `Costs.summary/2`, `Costs.spend_posture/2`). `left`
  is never below zero. nil when the company has no comparable limit.
  """
  def company_headroom(company_id) when is_binary(company_id) do
    days = Costs.spend_period(company_id).days
    posture = Costs.spend_posture(company_id, Costs.summary(company_id, days).total_cost)

    case posture.budget_limit do
      %Decimal{} = limit ->
        %{
          limit: limit,
          spent: posture.budget_spend,
          left: Decimal.max(posture.budget_remaining, Decimal.new("0")),
          days: days
        }

      nil ->
        nil
    end
  end

  @doc """
  `:provider` or `:breaker` for an agent paused by one of the three circuit
  breakers and by nobody else; nil for a person's, a budget or a company pause,
  and for an agent that is not governance-paused.
  """
  def breaker_pause_kind(
        %Agent{status: :paused, governance_status: "paused", paused_by_user_id: nil} = agent
      ) do
    if company_paused?(agent), do: nil, else: pause_kind(agent.pause_reason)
  end

  def breaker_pause_kind(_agent), do: nil

  @doc """
  The CEO's newest comment on the run's planning task that holds no
  `cympho-actions` block, cut to 280 characters. nil when there is none.
  """
  def latest_ceo_update(%GoalRun{planning_issue_id: issue_id, company_id: company_id})
      when is_binary(issue_id) do
    with {:ok, ceo} <- ceo(company_id),
         %Comment{} = comment <- newest_ceo_comment(issue_id, ceo.id) do
      %{
        body: comment.body |> String.trim() |> String.slice(0, @update_max_chars),
        at: comment.inserted_at,
        author: ceo
      }
    else
      _ -> nil
    end
  end

  def latest_ceo_update(_run), do: nil

  @doc """
  The dispatch gate (spec 5.5) as one query selecting `goal_id`. Built per call
  because it reads the clock. A goal is closed when its newest run is paused;
  or ended and not acknowledged; or running and past `stop_on`, at `max_runs`
  goal agent runs, or at `spend_limit_usd` goal spend (both counted since
  `started_at`, inside the run's company). Goals that never had a run are never
  selected. `goal_id` is never NULL, so `not in subquery(...)` is safe.
  """
  def closed_goal_ids_query do
    now = utc_now()

    from(r in GoalRun,
      as: :goal_run,
      where: not exists(newer_run_query()),
      where:
        r.status == ^:paused or
          (r.status == ^:ended and is_nil(r.acknowledged_at)) or
          (r.status == ^:running and
             (r.stop_on <= ^now or
                subquery(goal_run_count_query()) >= r.max_runs or
                subquery(goal_spend_query()) >= r.spend_limit_usd)),
      distinct: true,
      select: r.goal_id
    )
  end

  @doc "The goal ids `closed_goal_ids_query/0` selects."
  def closed_goal_ids, do: Repo.all(closed_goal_ids_query())

  # ── Helpers ──

  defp maybe_preload(nil, _opts), do: nil
  defp maybe_preload(run, opts), do: Repo.preload(run, Keyword.get(opts, :preload, []))

  defp seat?(%Agent{} = agent) do
    agent.role != :ceo and agent.status != :terminated and
      agent.governance_status != "terminated" and not Agents.temporary?(agent)
  end

  defp company_paused?(%Agent{runtime_config: %{"company_runtime_pause" => _marker}}), do: true
  defp company_paused?(_agent), do: false

  defp pause_kind("Provider circuit breaker" <> _rest), do: :provider
  defp pause_kind("No-progress circuit breaker" <> _rest), do: :breaker
  defp pause_kind("Adapter circuit breaker" <> _rest), do: :breaker
  defp pause_kind(_reason), do: nil

  defp newest_ceo_comment(issue_id, ceo_id) do
    from(c in Comment,
      where: c.issue_id == ^issue_id and c.author_type == "agent" and c.author_id == ^ceo_id,
      where: not like(c.body, "%```cympho-actions%"),
      order_by: [desc: c.inserted_at],
      limit: 1
    )
    |> Repo.one()
  end

  defp utc_now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  # A run of the same goal that is newer in the order started_at, inserted_at.
  defp newer_run_query do
    from(n in GoalRun,
      where:
        n.goal_id == parent_as(:goal_run).goal_id and
          (n.started_at > parent_as(:goal_run).started_at or
             (n.started_at == parent_as(:goal_run).started_at and
                n.inserted_at > parent_as(:goal_run).inserted_at)),
      select: 1
    )
  end

  defp goal_run_count_query do
    from(hr in Run,
      join: i in Issue,
      on: i.id == hr.issue_id,
      where:
        hr.company_id == parent_as(:goal_run).company_id and
          i.company_id == parent_as(:goal_run).company_id and
          i.goal_id == parent_as(:goal_run).goal_id and
          not is_nil(hr.started_at) and
          hr.started_at >= parent_as(:goal_run).started_at,
      select: count(hr.id)
    )
  end

  defp goal_spend_query do
    from(tu in TokenUsage,
      where:
        tu.company_id == parent_as(:goal_run).company_id and
          tu.goal_id == parent_as(:goal_run).goal_id and
          tu.inserted_at >= parent_as(:goal_run).started_at,
      select: coalesce(sum(tu.cost_usd), 0)
    )
  end
end
