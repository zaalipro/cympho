defmodule Cympho.Orchestrator.BacklogPlanner do
  @moduledoc """
  Per-company "what's next?" loop. The dispatcher only acts on issues that
  already exist; the planner watches for the gap above that — when a company
  has live mission goals but nothing in flight — and wakes the CEO so the
  fire-and-forget loop never goes silent.

  The planner runs a single timer (default every 5 minutes) and on each tick:

    1. Lists active companies.
    2. For each company, counts active issues (`:todo`, `:in_progress`,
       `:in_review`, `:blocked`) and active mission goals.
    3. If active issues == 0 and active missions > 0:
         a. Resolves the company CEO via `Agents.get_company_ceo/1`.
         b. Lazily creates (or re-uses) a synthetic "Mission Planning" issue
            for that CEO via `ensure_planning_issue/2`.
         c. Enqueues a `mission_idle` wake against the planning issue so the
            CEO's heartbeat picks it up on next broadcast.

  The planner intentionally does not wake more than once per company per
  `@cooldown_ms` window — the wake queue will coalesce duplicates anyway,
  but this keeps log noise down and avoids re-creating planning issues if
  someone deletes one out from under us. A hands-off run counts only the
  CEO's wakes on the run's current planning task.

  Disabled in tests via the `:start_backlog_planner?` app env flag (mirrors
  the watchdog/executor pattern in `Cympho.Application`).
  """

  use GenServer
  import Ecto.Query, warn: false

  alias Cympho.Repo
  alias Cympho.Agents
  alias Cympho.Companies
  alias Cympho.Companies.Company
  alias Cympho.Comments.Comment
  alias Cympho.Goals.Goal
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Wakes
  alias Cympho.GoalRuns
  alias Cympho.GoalRuns.GoalRun

  require Logger

  @default_check_interval :timer.minutes(5)
  @default_cooldown_ms :timer.minutes(15)

  # Statuses that count as "in flight" — if any issue in the company is in
  # one of these we consider the company busy and skip planning.
  @active_issue_statuses [:todo, :in_progress, :in_review, :blocked]

  @planning_issue_origin "backlog_planner"

  # Hands-off run path (spec 5.1). Goal work in these statuses, or blocked with
  # one of these pending resume wakes (the Dispatcher's own pair,
  # dispatcher.ex:2310-2318), keeps the run's goal busy.
  @moving_goal_work_statuses [:todo, :in_progress, :in_review]
  @blocked_resume_wake_reasons ["escalation_from_subordinate", "issue_children_completed"]

  @planning_issue_description "Synthetic planning issue. Cympho re-uses this issue whenever the company is idle but has live mission goals — the CEO operates on it to seed the next initiatives. Do NOT close this issue manually; the planner will clear and re-use it."

  # Spec section 7: the run's planning task is rotated so its history stays short.
  @planning_issue_comment_limit 200

  ## Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Triggers an immediate planner sweep, bypassing the timer."
  @spec sweep_now() :: :ok | {:error, :not_started}
  def sweep_now do
    case Process.whereis(__MODULE__) do
      nil ->
        {:error, :not_started}

      pid ->
        send(pid, :sweep)
        :ok
    end
  end

  @doc """
  Synchronously runs one planning sweep across all companies and returns a
  counters map. Useful from tests and from scheduled jobs.
  """
  @spec sweep_companies(keyword()) :: %{
          optional(:skipped_run_paused) => non_neg_integer(),
          optional(:skipped_run_ended) => non_neg_integer(),
          optional(:skipped_ceo_paused) => non_neg_integer(),
          optional(:skipped_company_paused) => non_neg_integer(),
          checked: non_neg_integer(),
          waked: non_neg_integer(),
          skipped_busy: non_neg_integer(),
          skipped_no_mission: non_neg_integer(),
          skipped_no_ceo: non_neg_integer(),
          skipped_cooldown: non_neg_integer(),
          errors: non_neg_integer()
        }
  def sweep_companies(opts \\ []) do
    companies = list_active_companies(opts)

    Enum.reduce(
      companies,
      %{
        checked: 0,
        waked: 0,
        skipped_busy: 0,
        skipped_no_mission: 0,
        skipped_no_ceo: 0,
        skipped_cooldown: 0,
        errors: 0
      },
      fn company, acc ->
        try do
          merge_counter(acc, plan_one_company(company.id, opts))
        rescue
          e ->
            Logger.warning(
              "[BacklogPlanner] error planning company #{company.id}: #{Exception.message(e)}"
            )

            Map.update!(acc, :errors, &(&1 + 1))
        end
      end
    )
  end

  @doc """
  Plans for a single company. Returns the per-company counter delta for
  `sweep_companies/1` to merge.

  A company with an open hands-off run takes the run path (spec 5.1): a
  running run plans only its goal, on the run's own planning task; a paused
  run is skipped. A company with no open run keeps the legacy path.
  """
  @spec plan_one_company(binary(), keyword()) :: map()
  def plan_one_company(company_id, opts \\ []) when is_binary(company_id) do
    base = %{checked: 1}

    case GoalRuns.active_run(company_id) do
      %GoalRun{status: :running} = run -> plan_goal_run(run, base, opts)
      %GoalRun{status: :paused} -> Map.put(base, :skipped_run_paused, 1)
      nil -> plan_legacy(company_id, base, opts)
    end
  end

  @doc """
  Goal work under `goal_id` that is moving: in todo, in progress or in review,
  or blocked with a pending resume wake. Planning tasks are left out.

  The hands-off run path treats the goal as busy while this is not empty, and
  `complete_goal` is refused while it is not empty (spec 5.1, 5.2).
  """
  @spec moving_goal_work_query(binary(), binary()) :: Ecto.Query.t()
  def moving_goal_work_query(company_id, goal_id)
      when is_binary(company_id) and is_binary(goal_id) do
    from i in Issue,
      as: :issue,
      where: i.company_id == ^company_id and i.goal_id == ^goal_id,
      where: is_nil(i.origin_type) or i.origin_type != ^@planning_issue_origin,
      where:
        i.status in ^@moving_goal_work_statuses or
          (i.status == ^:blocked and
             exists(
               from w in Cympho.Wakes.AgentWake,
                 where:
                   w.issue_id == parent_as(:issue).id and w.status == "pending" and
                     w.reason in ^@blocked_resume_wake_reasons and
                     (is_nil(parent_as(:issue).assignee_id) or
                        w.agent_id == parent_as(:issue).assignee_id)
             ))
  end

  # The attached task is not goal work even if its planning origin has been edited.
  defp exclude_run_pointer(query, nil), do: query
  defp exclude_run_pointer(query, id), do: where(query, [i], i.id != ^id)

  defp plan_legacy(company_id, base, opts) do
    cond do
      active_issue_count(company_id) > 0 ->
        Map.put(base, :skipped_busy, 1)

      active_mission_count(company_id) == 0 ->
        Map.put(base, :skipped_no_mission, 1)

      true ->
        case Agents.get_company_ceo(company_id) do
          {:ok, ceo} ->
            case do_wake_ceo(ceo, company_id, opts) do
              :ok ->
                Map.put(base, :waked, 1)

              :skip ->
                Map.put(base, :skipped_cooldown, 1)

              {:error, reason} ->
                base
                |> Map.put(:errors, 1)
                |> Map.put(:error, reason)
            end

          _ ->
            Map.put(base, :skipped_no_ceo, 1)
        end
    end
  end

  defp plan_goal_run(%GoalRun{} = run, base, opts) do
    cond do
      not company_active?(run.company_id) ->
        Map.put(base, :skipped_company_paused, 1)

      moving_goal_work_query(run.company_id, run.goal_id)
      |> exclude_run_pointer(run.planning_issue_id)
      |> Repo.exists?() ->
        Map.put(base, :skipped_busy, 1)

      true ->
        case GoalRuns.ceo(run.company_id) do
          {:ok, %Cympho.Agents.Agent{status: status, governance_status: governance_status}}
          when status == :paused or governance_status == "paused" ->
            Map.put(base, :skipped_ceo_paused, 1)

          {:ok, ceo} ->
            case wake_ceo_for_run(run, ceo, opts) do
              :ok ->
                Map.put(base, :waked, 1)

              :skip ->
                Map.put(base, :skipped_cooldown, 1)

              {:skip, key} ->
                Map.put(base, key, 1)

              {:error, reason} ->
                base
                |> Map.put(:errors, 1)
                |> Map.put(:error, reason)
            end

          {:error, :not_found} ->
            Map.put(base, :skipped_no_ceo, 1)
        end
    end
  end

  @doc """
  Lazily creates (or re-uses) a synthetic "Mission Planning" issue assigned
  to the company CEO. Used as the operating issue for `mission_idle` wakes
  so the orchestrator (which always runs in the context of an issue) has
  somewhere to land.

  Returns `{:ok, issue}` or `{:error, reason}`.
  """
  @spec ensure_planning_issue(binary(), Cympho.Agents.Agent.t() | nil) ::
          {:ok, Issue.t()} | {:error, term()}
  def ensure_planning_issue(company_id, ceo_agent \\ nil) when is_binary(company_id) do
    ceo = resolve_ceo_arg(ceo_agent, company_id)

    case fetch_planning_issue(company_id) do
      %Issue{} = existing ->
        # Force the planning issue back to a clean :todo with the CEO
        # assigned. Without this it would stay in :in_progress after a CEO
        # run and the dispatcher would never re-pick it up — and we'd skip
        # planning forever because the planner counts :in_progress as
        # "busy" (with the planning-issue exception).
        reset_planning_issue(existing, ceo)

      nil ->
        # Pick the company's first active project as the planning issue's
        # home. `Issues.create_issue` calls `maybe_generate_identifier`
        # which requires a non-nil project_id to fetch the prefix. Fall
        # back to nil if a company has no projects (rare but possible).
        project_id = first_active_project_id(company_id)

        attrs = %{
          title: "Mission Planning",
          description: @planning_issue_description,
          status: :todo,
          priority: "high",
          company_id: company_id,
          project_id: project_id,
          assignee_id: ceo && ceo.id,
          assigned_role: "ceo",
          origin_type: @planning_issue_origin,
          origin_id: company_id,
          actor_type: "system",
          actor_id: nil
        }

        Issues.create_issue(attrs)
    end
  end

  defp first_active_project_id(company_id) do
    Repo.one(
      from p in Cympho.Projects.Project,
        where: p.company_id == ^company_id and p.status == :active,
        order_by: [asc: p.inserted_at],
        limit: 1,
        select: p.id
    )
  end

  # Accepts either a raw %Agent{}, nil, or a {:ok, agent} | {:error, _} tuple
  # from `Agents.get_company_ceo/1`. Returns a %Agent{} or nil.
  defp resolve_ceo_arg(%Cympho.Agents.Agent{} = agent, _company_id), do: agent

  defp resolve_ceo_arg(nil, company_id) when is_binary(company_id) do
    case Agents.get_company_ceo(company_id) do
      {:ok, %Cympho.Agents.Agent{} = ceo} -> ceo
      _ -> nil
    end
  end

  defp resolve_ceo_arg(_, _), do: nil

  defp reset_planning_issue(%Issue{} = issue, ceo) do
    ceo_id = ceo && ceo.id

    cond do
      issue.status == :todo and issue.assignee_id == ceo_id ->
        {:ok, issue}

      # A live orchestrator is mid-run on the planning issue (planning
      # issues don't count toward `active_issue_count`, so a long CEO
      # planning session plus an expired cooldown lands here). Releasing
      # it now would yank the issue out from under the running session and
      # double-dispatch it.
      Cympho.Orchestrator.whereis(issue.id) != nil ->
        {:error, :planning_issue_in_use}

      true ->
        # `force_release_issue` clears assignee + flips status. Then we
        # re-attach the CEO as assignee in a follow-up update so the
        # dispatcher's normal `checkout_issue` path picks the issue up
        # without contention with another agent.
        with {:ok, released} <- Issues.force_release_issue(issue, :todo),
             {:ok, attached} <-
               Issues.update_issue(released, %{
                 assignee_id: ceo_id,
                 assigned_role: "ceo"
               }) do
          {:ok, attached}
        end
    end
  end

  ## Hands-off run planning task (spec 5.1, contract C.8)

  defp company_active?(company_id) do
    case Repo.get(Company, company_id) do
      %Company{} = company -> Companies.active?(company)
      nil -> false
    end
  end

  defp wake_ceo_for_run(%GoalRun{} = run, ceo, opts) do
    cooldown_ms = Keyword.get(opts, :cooldown_ms, @default_cooldown_ms)

    if recently_waked?(ceo.id, cooldown_ms, run.planning_issue_id) do
      :skip
    else
      case ensure_run_planning_issue_tx(run) do
        {:ok, {planning_issue, locked_ceo}} ->
          enqueue_run_planning_wake(run, planning_issue, locked_ceo, cooldown_ms)

        {:skip, key} ->
          {:skip, key}

        {:error, reason} ->
          Logger.warning("hands-off planning preparation failed",
            company_id: run.company_id,
            agent_id: ceo.id,
            goal_run_id: run.id,
            component: "goal_runs",
            reason: inspect(reason)
          )

          {:error, reason}
      end
    end
  end

  # Lock order: Company -> GoalRun -> selected CEO Agent -> planning Issue.
  # Planning-task and pointer database writes commit or roll back together.
  # Existing issue publications/provider release are not deferred by this transaction.
  defp ensure_run_planning_issue_tx(%GoalRun{} = run) do
    tx_result =
      Repo.transaction(fn ->
        # The company mutex must allow company-referencing FK inserts (D46).
        company =
          Repo.one(
            from c in Company,
              where: c.id == ^run.company_id,
              lock: "FOR NO KEY UPDATE"
          )

        locked_run = Repo.one(from r in GoalRun, where: r.id == ^run.id, lock: "FOR UPDATE")

        with {:company, true} <- {:company, not is_nil(company) and Companies.active?(company)},
             {:run, %GoalRun{status: :running} = locked_run} <- {:run, locked_run},
             {:busy, false} <-
               {:busy,
                moving_goal_work_query(locked_run.company_id, locked_run.goal_id)
                |> exclude_run_pointer(locked_run.planning_issue_id)
                |> Repo.exists?()},
             {:ceo, {:ok, selected_ceo}} <- {:ceo, GoalRuns.ceo(locked_run.company_id)},
             {:ceo,
              %Cympho.Agents.Agent{
                company_id: company_id,
                role: :ceo,
                status: status,
                governance_status: governance_status
              } = locked_ceo}
             when company_id == locked_run.company_id and
                    status not in [:terminated, :pending_approval] and
                    governance_status not in ["terminated", "pending_approval"] <-
               {:ceo,
                Repo.one(
                  from a in Cympho.Agents.Agent,
                    where: a.id == ^selected_ceo.id,
                    lock: "FOR NO KEY UPDATE"
                )},
             {:ceo_paused, false} <-
               {:ceo_paused, status == :paused or governance_status == "paused"},
             {:ok, planning_issue} <- ensure_run_planning_issue(locked_run, locked_ceo) do
          {:ok, {planning_issue, locked_ceo}}
        else
          {:company, false} ->
            Repo.rollback({:skip, :skipped_company_paused})

          {:run, %GoalRun{status: :paused}} ->
            Repo.rollback({:skip, :skipped_run_paused})

          {:run, _ended_or_nil} ->
            Repo.rollback({:skip, :skipped_run_ended})

          {:busy, true} ->
            Repo.rollback({:skip, :skipped_busy})

          {:ceo_paused, true} ->
            Repo.rollback({:skip, :skipped_ceo_paused})

          {:ceo, _missing_or_ineligible} ->
            Repo.rollback({:skip, :skipped_no_ceo})

          {:error, reason} ->
            Repo.rollback(reason)
        end
      end)

    case tx_result do
      {:ok, {:ok, payload}} -> {:ok, payload}
      {:error, {:skip, key}} -> {:skip, key}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error in Postgrex.Error ->
      case error.postgres do
        %{code: :lock_not_available} -> {:skip, :skipped_busy}
        _ -> reraise error, __STACKTRACE__
      end
  end

  defp enqueue_run_planning_wake(%GoalRun{} = run, %Issue{} = planning_issue, ceo, cooldown_ms) do
    run_id = run.id
    planning_id = planning_issue.id
    ceo_id = ceo.id

    # This is a snapshot: a Stop that commits between this check and the wake insert can
    # leave a pending wake on a cancelled planning task. Part 3 excludes it from dispatch.
    with :ok <-
           check_post_commit_wake_eligibility(
             run.company_id,
             run.goal_id,
             run_id,
             planning_id,
             ceo_id,
             cooldown_ms
           ) do
      metadata = %{
        "company_id" => run.company_id,
        "goal_run_id" => run.id,
        "swept_at" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      case Wakes.wake_for_mission_idle(ceo.id, planning_issue.id, metadata) do
        {:ok, _wake} ->
          :ok

        {:error, reason} ->
          Logger.warning("hands-off planning wake failed",
            company_id: run.company_id,
            agent_id: ceo.id,
            issue_id: planning_issue.id,
            goal_run_id: run.id,
            component: "goal_runs",
            reason: inspect(reason)
          )

          {:error, reason}
      end
    end
  end

  defp check_post_commit_wake_eligibility(
         company_id,
         goal_id,
         run_id,
         planning_id,
         ceo_id,
         cooldown_ms
       ) do
    cond do
      not company_active?(company_id) ->
        {:skip, :skipped_company_paused}

      recently_waked?(ceo_id, cooldown_ms, planning_id) ->
        :skip

      moving_goal_work_query(company_id, goal_id)
      |> exclude_run_pointer(planning_id)
      |> Repo.exists?() ->
        {:skip, :skipped_busy}

      true ->
        case GoalRuns.running_run(company_id) do
          %GoalRun{id: ^run_id, planning_issue_id: ^planning_id} = current_run ->
            check_post_commit_ceo_and_issue(current_run, planning_id, ceo_id)

          nil ->
            case GoalRuns.active_run(company_id) do
              %GoalRun{status: :paused} -> {:skip, :skipped_run_paused}
              _ -> {:skip, :skipped_run_ended}
            end

          _changed ->
            {:skip, :skipped_busy}
        end
    end
  end

  defp check_post_commit_ceo_and_issue(%GoalRun{} = run, planning_id, ceo_id) do
    with {:ceo,
          {:ok,
           %Cympho.Agents.Agent{
             id: ^ceo_id,
             status: status,
             governance_status: governance_status
           }}}
         when status != :paused and governance_status != "paused" <-
           {:ceo, GoalRuns.ceo(run.company_id)},
         {:issue, %Issue{} = issue} <- {:issue, Repo.get(Issue, planning_id)},
         :ok <- validate_run_planning_identity(run, issue) do
      if issue.status in [:done, :cancelled], do: {:skip, :skipped_busy}, else: :ok
    else
      {:ceo, {:ok, %Cympho.Agents.Agent{status: :paused}}} ->
        {:skip, :skipped_ceo_paused}

      {:ceo, {:ok, %Cympho.Agents.Agent{governance_status: "paused"}}} ->
        {:skip, :skipped_ceo_paused}

      {:ceo, {:error, :not_found}} ->
        {:skip, :skipped_no_ceo}

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:skip, :skipped_busy}
    end
  end

  defp validate_run_planning_identity(%GoalRun{} = run, %Issue{} = issue) do
    if issue.company_id == run.company_id and issue.goal_id == run.goal_id and
         issue.origin_type == @planning_issue_origin and issue.origin_id == run.company_id and
         issue.id == run.planning_issue_id do
      :ok
    else
      {:error, :planning_issue_identity_mismatch}
    end
  end

  # One planning task per run, with the run's goal id from creation, so its
  # planning cost is charged to the goal and nothing carries over between runs.
  defp ensure_run_planning_issue(%GoalRun{} = run, ceo) do
    case open_run_planning_issue(run) do
      nil ->
        create_run_planning_issue(run, ceo)

      %Issue{} = issue ->
        if planning_comment_count(issue.id) > @planning_issue_comment_limit,
          do: rotate_run_planning_issue(run, issue, ceo),
          else: reset_run_planning_issue(issue, ceo)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp open_run_planning_issue(%GoalRun{planning_issue_id: nil}), do: nil

  defp open_run_planning_issue(%GoalRun{planning_issue_id: issue_id} = run) do
    case Repo.one(from i in Issue, where: i.id == ^issue_id, lock: "FOR UPDATE NOWAIT") do
      %Issue{} = issue ->
        with :ok <- validate_run_planning_identity(run, issue) do
          if issue.status in [:done, :cancelled], do: nil, else: issue
        end

      nil ->
        nil
    end
  end

  defp create_run_planning_issue(%GoalRun{} = run, ceo) do
    attrs = %{
      title: "Mission Planning",
      description: @planning_issue_description,
      status: :todo,
      priority: "high",
      company_id: run.company_id,
      project_id: first_active_project_id(run.company_id),
      goal_id: run.goal_id,
      assignee_id: ceo.id,
      assigned_role: "ceo",
      origin_type: @planning_issue_origin,
      origin_id: run.company_id,
      actor_type: "system",
      actor_id: nil
    }

    with {:ok, issue} <- Issues.create_issue(attrs),
         {:ok, _run} <- GoalRuns.put_planning_issue(run, issue.id) do
      {:ok, issue}
    end
  end

  # Called under the planning Issue lock before either reset branch or rotation.
  # An unavailable worker ledger is not evidence that execution has stopped.
  defp ensure_run_planning_issue_unused(%Issue{} = issue) do
    cond do
      Cympho.Orchestrator.whereis(issue.id) != nil ->
        {:error, :planning_issue_in_use}

      Cympho.AdapterSessions.owners_for_issue(issue.id) != {:ok, []} ->
        {:error, :planning_issue_in_use}

      Repo.exists?(
        from r in Cympho.HeartbeatEngine.Run,
          where: r.company_id == ^issue.company_id and r.issue_id == ^issue.id,
          where: r.status in ["pending", "queued", "running"]
      ) ->
        {:error, :planning_issue_in_use}

      true ->
        :ok
    end
  end

  # As the legacy reset, plus it clears the decomposition park a seed left
  # (spec 5.1). The force_release_issue/2 path has no status guard, so it works from :blocked.
  defp reset_run_planning_issue(%Issue{} = issue, ceo) do
    monitor =
      Map.drop(issue.monitor_state || %{}, ["decomposition_parked", "decomposition_owner_id"])

    with :ok <- ensure_run_planning_issue_unused(issue) do
      cond do
        issue.status == :todo and issue.assignee_id == ceo.id and
            monitor == (issue.monitor_state || %{}) ->
          {:ok, issue}

        true ->
          with {:ok, released} <- Issues.force_release_issue(issue, :todo),
               {:ok, attached} <-
                 Issues.update_issue(released, %{
                   assignee_id: ceo.id,
                   assigned_role: "ceo",
                   monitor_state: monitor
                 }) do
            {:ok, attached}
          end
      end
    end
  end

  defp rotate_run_planning_issue(%GoalRun{} = run, %Issue{} = issue, ceo) do
    with :ok <- ensure_run_planning_issue_unused(issue),
         {:ok, _cancelled} <- Issues.transition_issue(issue, :cancelled) do
      create_run_planning_issue(run, ceo)
    end
  end

  defp planning_comment_count(issue_id) do
    Repo.one(from c in Comment, where: c.issue_id == ^issue_id, select: count(c.id)) || 0
  end

  ## Server callbacks

  @impl true
  def init(opts) do
    schedule_sweep(opts)
    {:ok, %{opts: opts, last_swept_at: nil}}
  end

  @impl true
  def handle_info(:sweep, state) do
    counters = sweep_companies(state.opts)

    if counters.waked > 0 do
      Logger.info("[BacklogPlanner] sweep counters=#{inspect(counters)}")
    end

    schedule_sweep(state.opts)
    {:noreply, %{state | last_swept_at: DateTime.utc_now()}}
  end

  # Kick from GoalRuns.start/3 and resume/2 after their commit (spec 5.1,
  # contract C.7). It plans one company in this process and leaves the sweep
  # timer alone: the :sweep clause re-arms it, so routing the kick through
  # sweep_now/0 would start a second timer chain.
  def handle_info({:plan_company, company_id}, state) when is_binary(company_id) do
    try do
      if company_active?(company_id) do
        counters = plan_one_company(company_id, state.opts)

        if Map.get(counters, :waked, 0) > 0 do
          Logger.info("hands-off planning kick woke the CEO",
            company_id: company_id,
            component: "goal_runs"
          )
        end
      end
    rescue
      e ->
        Logger.warning("hands-off planning kick failed",
          company_id: company_id,
          component: "goal_runs",
          reason: Exception.message(e)
        )
    end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  ## Internal

  defp schedule_sweep(opts) do
    interval = Keyword.get(opts, :check_interval_ms, @default_check_interval)
    Process.send_after(self(), :sweep, interval)
  end

  defp list_active_companies(opts) do
    case Keyword.get(opts, :company_ids) do
      ids when is_list(ids) ->
        Repo.all(from c in Company, where: c.id in ^ids)

      _ ->
        Companies.list_companies()
        |> Enum.filter(&Companies.active?/1)
    end
  end

  defp active_issue_count(company_id) do
    Repo.one(
      from i in Issue,
        where: i.company_id == ^company_id and i.status in ^@active_issue_statuses,
        # Exclude planning issues — they're synthetic and otherwise the
        # planner would consider every company "busy" forever after the
        # first wake.
        where: i.origin_type != ^@planning_issue_origin or is_nil(i.origin_type),
        select: count(i.id)
    ) || 0
  end

  defp active_mission_count(company_id) do
    Repo.one(
      from g in Goal,
        as: :goal,
        where:
          g.company_id == ^company_id and
            g.goal_type == ^:mission and
            g.status == "active",
        # A goal that ever had a hands-off run is planned only by the run path
        # (spec 5.1, risk 9).
        where: not exists(from r in GoalRun, where: r.goal_id == parent_as(:goal).id),
        select: count(g.id)
    ) || 0
  end

  # Legacy planning tasks carry no goal id (see ensure_planning_issue/2).
  # A task still pointed at by a run is never reused, even if its goal id was cleared.
  defp fetch_planning_issue(company_id) do
    Repo.one(
      from i in Issue,
        as: :issue,
        where:
          i.company_id == ^company_id and
            i.origin_type == ^@planning_issue_origin and
            i.status != :cancelled and
            is_nil(i.goal_id),
        where: not exists(from r in GoalRun, where: r.planning_issue_id == parent_as(:issue).id),
        order_by: [desc: i.inserted_at],
        limit: 1
    )
  end

  defp do_wake_ceo(ceo, company_id, opts) do
    cooldown_ms = Keyword.get(opts, :cooldown_ms, @default_cooldown_ms)

    if recently_waked?(ceo.id, cooldown_ms) do
      :skip
    else
      case ensure_planning_issue(company_id, ceo) do
        {:ok, planning_issue} ->
          metadata = %{
            "company_id" => company_id,
            "active_missions" => active_mission_count(company_id),
            "swept_at" => DateTime.utc_now() |> DateTime.to_iso8601()
          }

          case Wakes.wake_for_mission_idle(ceo.id, planning_issue.id, metadata) do
            {:ok, _wake} ->
              :ok

            {:error, reason} ->
              Logger.warning(
                "[BacklogPlanner] wake_for_mission_idle failed for company #{company_id}: #{inspect(reason)}"
              )

              {:error, reason}
          end

        {:error, reason} ->
          Logger.warning(
            "[BacklogPlanner] ensure_planning_issue failed for company #{company_id}: #{inspect(reason)}"
          )

          {:error, reason}
      end
    end
  end

  defp recently_waked?(ceo_agent_id, cooldown_ms) do
    cutoff =
      DateTime.utc_now()
      |> DateTime.add(-div(cooldown_ms, 1000), :second)

    Repo.exists?(
      from w in Cympho.Wakes.AgentWake,
        where:
          w.agent_id == ^ceo_agent_id and
            w.reason == "mission_idle" and
            w.inserted_at > ^cutoff
    )
  end

  defp recently_waked?(_ceo_agent_id, _cooldown_ms, nil), do: false

  defp recently_waked?(ceo_agent_id, cooldown_ms, planning_id) do
    cutoff = DateTime.add(DateTime.utc_now(), -div(cooldown_ms, 1000), :second)

    Repo.exists?(
      from w in Cympho.Wakes.AgentWake,
        where:
          w.agent_id == ^ceo_agent_id and w.issue_id == ^planning_id and
            w.reason == "mission_idle" and w.inserted_at > ^cutoff
    )
  end

  defp merge_counter(acc, delta) do
    Enum.reduce(delta, acc, fn {k, v}, acc ->
      if is_number(v) do
        Map.update(acc, k, v, &(&1 + v))
      else
        acc
      end
    end)
  end
end
