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

  require Logger

  alias Cympho.Agents
  alias Cympho.Agents.Agent
  alias Cympho.AuditTrail
  alias Cympho.Comments.Comment
  alias Cympho.Companies
  alias Cympho.Companies.Company
  alias Cympho.CompanyRBAC
  alias Cympho.Costs
  alias Cympho.Finances.TokenUsage
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.Goals
  alias Cympho.Goals.Goal
  alias Cympho.HeartbeatEngine
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Orchestrator
  alias Cympho.Orchestrator.Dispatcher
  alias Cympho.OwnerAttention
  alias Cympho.PubSubGuard
  alias Cympho.Repo
  alias Cympho.Workspaces

  @open_statuses [:running, :paused]
  @checks_late_seconds 15 * 60
  @memory_denial_max_age_ms 600_000
  @planning_origin "backlog_planner"
  @update_max_chars 280
  @task_statuses [:backlog, :todo, :in_progress, :in_review, :blocked, :done, :cancelled]
  @system_actor_id "00000000-0000-0000-0000-000000000000"
  @summary_max_bytes 4_096
  @redrive_window_seconds 15 * 60
  @active_run_statuses ~w(pending queued running)
  @expected_finish_fields [
    :status,
    :paused_at,
    :idle_since,
    :last_ticked_at,
    :zero_progress_cycles
  ]

  # ── Lifecycle ──

  @doc "Whether starting or resuming goal runs is enabled. Defaults to false."
  @spec activation_enabled?() :: boolean()
  def activation_enabled? do
    Application.get_env(:cympho, :goal_run_activation_enabled?, false) === true
  end

  @doc """
  The first reason a run of `goal` cannot be started by `user`, or nil, in
  order: `:not_active_mission`, `:forbidden`, `:goal_runs_off`, `:company_paused`,
  `{:run_open, run}` (any open run of the company, goal preloaded),
  `:agents_off` (Watchdog or planner not running, Dispatcher disabled, or
  heartbeats not delegating to it), `:no_ceo` (via `ceo/1`),
  `{:ceo_paused, ceo}` (paused by a person, a budget stop or a company pause;
  a breaker pause does not block, `start/3` lifts it).
  """
  def start_blocker(%Goal{} = goal, user) do
    pre_ceo_blocker(goal, user) ||
      case ceo_for_start(goal.company_id) do
        {:ok, _ceo, _resume?} -> nil
        {:error, reason} -> reason
      end
  end

  @doc """
  The launch form's changeset: the four limits cast and checked as `start/3`
  checks them (seats filled today, a future stop date, positive finite numbers,
  the company's headroom). No blockers, no write.
  """
  def change_start(%Goal{} = goal, attrs \\ %{}) do
    start_changeset(
      %GoalRun{company_id: goal.company_id, goal_id: goal.id},
      goal,
      attrs,
      utc_now()
    )
  end

  @doc """
  Starts a hands-off run of `goal` for `user` with four limits: `"max_agents"`,
  `"spend_limit_usd"`, `"stop_on"` (a `DateTime`, a `Date` or `"YYYY-MM-DD"`,
  which means that day at the start's UTC time of day) and `"max_runs"`.

  Returns `{:error, :goal_runs_off}` for an authorized active mission when activation is off.
  Checks pre-CEO blockers, then limit fields and headroom (`action: :insert`)
  using a preflight clock, then CEO eligibility (`ceo/1`). Under the `Company`
  `FOR NO KEY UPDATE` lock (`Company -> GoalRun -> Agent` order), rechecks mutable
  blockers before reading the run's second. It must be strictly later than every
  start in the company and every end of this goal in the company (else
  `{:error, :start_too_soon}`). Uses that second for the run's clocks, stop-date
  conversion and validation, and automatic acknowledgement. Rechecks seats/headroom,
  inserts the run, acknowledges this goal's unacknowledged ended runs, and either resumes
  the observed breaker-paused CEO and verifies it is still selected, or confirms
  the live CEO stayed unpaused (else rolls back with `{:error, :stale_state}`).
  A missing company returns `{:error, :not_active_mission}`, rolling back if
  discovered inside the transaction.

  After commit (each step independently isolated via `effect/3`): publishes the
  resumed CEO when resumed, writes audit rows, notifies the owner queue,
  broadcasts and sends an advisory `{:plan_company, company_id}` message to the
  planner (subject to the 15-minute cooldown).
  """
  def start(%Goal{} = goal, user, attrs) do
    case pre_ceo_blocker(goal, user) do
      nil -> do_start(goal, user, attrs)
      blocker -> {:error, blocker}
    end
  end

  @doc "Pauses a running run: nothing new starts under the goal; runs in flight finish."
  def pause(%GoalRun{} = run, user) do
    now = utc_now()

    with :ok <- authorize(user, run.company_id),
         {:ok, paused} <-
           write_status(
             run.id,
             run.company_id,
             :running,
             [status: :paused, paused_at: now, updated_at: now],
             :not_running
           ) do
      effect(paused, :audit, fn -> audit(paused, "goal_run_paused", {:user, user.id}) end)
      effect(paused, :broadcast, fn -> broadcast(paused) end)
      {:ok, paused}
    end
  end

  @doc """
  Resumes a paused run, restarts the stall clock and asks the planner to plan.
  Returns `{:error, :goal_runs_off}` after authorization if activation is off.
  """
  def resume(%GoalRun{} = run, user) do
    now = utc_now()

    with :ok <- authorize(user, run.company_id),
         true <- activation_enabled?() || {:error, :goal_runs_off},
         {:ok, resumed} <-
           write_status(
             run.id,
             run.company_id,
             :paused,
             [status: :running, paused_at: nil, idle_since: now, updated_at: now],
             :not_paused
           ) do
      effect(resumed, :audit, fn -> audit(resumed, "goal_run_resumed", {:user, user.id}) end)
      effect(resumed, :broadcast, fn -> broadcast(resumed) end)
      effect(resumed, :kick_planner, fn -> kick_planner(resumed.company_id) end)
      {:ok, resumed}
    end
  end

  @doc """
  The owner's Stop run: finishes the run as `:owner_stopped`. Work under the goal stops now.
  """
  def stop(%GoalRun{} = run, user) do
    with :ok <- authorize(user, run.company_id) do
      case Repo.get_by(GoalRun, id: run.id, company_id: run.company_id) do
        nil -> {:error, :already_ended}
        current -> finish(current, :owner_stopped, actor: {:user, user.id})
      end
    end
  end

  @doc """
  Ends an open run with `reason`. One statement: only a running or paused run
  matching `expected:` changes, so the first finish wins. Zero matched rows
  returns `{:error, :stale_state}` when `expected:` was supplied (even empty),
  otherwise `{:error, :already_ended}`. Neither refusal runs effects.

  Options: `summary:` (cut to 4 KB on a UTF-8 boundary), `actor:`
  (`{:user, id}`, `{:agent, id}` or `:system`, the default), and `expected:`
  (nil-safe subset of `[:status, :paused_at, :idle_since, :last_ticked_at,
  :zero_progress_cycles]`).

  Call this outside a transaction or in one that defers effects until commit.
  In a plain `Repo.transaction`, the effects run before the outer commit.

  Effects after commit: exact-owner controllers and orphan goal work in progress
  are stopped without cancelling goal-work wakes or successor checkouts; the
  captured planning task is cancelled when still owned and open, including its
  pending/running wakes. One audit row when the finish effects run and the
  best-effort insert succeeds; a process death between commit and effects can
  leave the ended run without it (contract H.1).
  Effect (4) tries to hand over the `goal_run_ended` message when the effects run.
  In an Orchestrator turn, it queues the run ID until the turn is settled.
  Then `OwnerAttention.notify_changed/1` and the broadcast. Each effect is isolated
  so one failure never skips later steps.
  """
  def finish(run_or_id, reason, opts \\ [])

  def finish(%GoalRun{id: id}, reason, opts), do: finish(id, reason, opts)

  def finish(id, reason, opts) when is_binary(id) do
    if reason not in GoalRun.stop_reasons() do
      raise ArgumentError, "unknown goal run stop reason: #{inspect(reason)}"
    end

    now = utc_now()
    expected = Keyword.get(opts, :expected, [])

    set =
      [status: :ended, stop_reason: reason, ended_at: now, updated_at: now] ++
        summary_set(Keyword.get(opts, :summary))

    base = from(r in GoalRun, where: r.id == ^id and r.status in ^@open_statuses)
    guarded = filter_expected(base, expected, @expected_finish_fields)

    guarded
    |> select([r], r)
    |> Repo.update_all(set: set)
    |> case do
      {1, [ended]} ->
        actor = Keyword.get(opts, :actor, :system)
        after_commit(fn -> run_finish_effects(ended, actor) end)
        {:ok, ended}

      {0, []} ->
        if Keyword.has_key?(opts, :expected) do
          {:error, :stale_state}
        else
          {:error, :already_ended}
        end
    end
  end

  @doc """
  The owner closes an ended run: sets `acknowledged_at` under a `Company`
  (`FOR NO KEY UPDATE`) then `GoalRun` (`FOR UPDATE`) lock. This serializes
  acknowledgement with cleanup eligibility/snapshot selection and database
  cleanup. An exact-owner controller stop captured before acknowledgement may
  still complete afterward. The goal's open tasks run again under normal rules
  and the run's seat cap ends.
  `{:error, :not_ended}` for a run that is open or already acknowledged.
  """
  def acknowledge(%GoalRun{} = run, user) do
    now = utc_now()

    with :ok <- authorize(user, run.company_id),
         {:ok, acknowledged} <- lock_and_acknowledge(run.company_id, run.id, now) do
      effect(acknowledged, :audit, fn ->
        audit(acknowledged, "goal_run_acknowledged", {:user, user.id})
      end)

      effect(acknowledged, :notify_changed, fn ->
        OwnerAttention.notify_changed(acknowledged.company_id)
      end)

      effect(acknowledged, :broadcast, fn -> broadcast(acknowledged) end)

      effect(acknowledged, :poll_company, fn ->
        Dispatcher.poll_company(acknowledged.company_id)
      end)

      {:ok, acknowledged}
    end
  end

  @doc """
  Counts one accepted seed of the CEO on a running run's planning task: a seed
  with a new task adds a cycle and clears `zero_progress_cycles`; an
  all-duplicate seed adds one to `zero_progress_cycles`. Runs inside the action
  batch; the broadcast waits for the commit.
  """
  def record_seed(%GoalRun{id: id}, new_task?) when is_binary(id) and is_boolean(new_task?) do
    now = utc_now()

    updates =
      if new_task?,
        do: [inc: [cycle_count: 1], set: [zero_progress_cycles: 0, updated_at: now]],
        else: [inc: [zero_progress_cycles: 1], set: [updated_at: now]]

    from(r in GoalRun, where: r.id == ^id and r.status == ^:running, select: r)
    |> Repo.update_all(updates)
    |> case do
      {1, [updated]} ->
        after_commit(fn -> effect(updated, :broadcast, fn -> broadcast(updated) end) end)
        {:ok, updated}

      {0, []} ->
        if Repo.exists?(from(r in GoalRun, where: r.id == ^id)),
          do: {:error, :not_running},
          else: {:error, :not_found}
    end
  end

  @doc """
  Stores the running run's planning task, requiring its `planning_issue_id` to
  match the snapshot's pointer (including `nil`). Called by the planner, outside
  any batch. No broadcast.
  """
  def put_planning_issue(%GoalRun{id: id, planning_issue_id: expected_issue_id}, issue_id)
      when is_binary(id) and is_binary(issue_id) do
    from(r in GoalRun, where: r.id == ^id and r.status == ^:running)
    |> filter_nullable(:planning_issue_id, expected_issue_id)
    |> select([r], r)
    |> Repo.update_all(set: [planning_issue_id: issue_id, updated_at: utc_now()])
    |> case do
      {1, [updated]} ->
        {:ok, updated}

      {0, []} ->
        case Repo.get(GoalRun, id) do
          nil -> {:error, :not_found}
          %GoalRun{status: status} when status != :running -> {:error, :not_running}
          %GoalRun{} -> {:error, :stale_state}
        end
    end
  end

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

  @doc """
  The goal's newest run (started_at, inserted_at, both descending), or nil.
  `company_id:` counts only the runs recorded under that company.
  """
  def latest_run(goal_id, opts \\ [])

  def latest_run(goal_id, opts) when is_binary(goal_id) do
    from(r in GoalRun,
      where: r.goal_id == ^goal_id,
      order_by: [desc: r.started_at, desc: r.inserted_at],
      limit: 1
    )
    |> in_company(Keyword.fetch(opts, :company_id))
    |> Repo.one()
    |> maybe_preload(opts)
  end

  def latest_run(_goal_id, _opts), do: nil

  defp in_company(query, :error), do: query

  defp in_company(query, {:ok, company_id}) when is_binary(company_id),
    do: where(query, [r], r.company_id == ^company_id)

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

  @doc """
  The planning tasks of ended runs, as one query selecting `planning_issue_id`.
  Such a task is never started automatically, whether or not the run's report
  was acknowledged and whether or not a newer run exists (part 3 leaves these
  ids out of dispatch). Runs without a planning task are left out, so no id is
  NULL and `not in subquery(...)` is safe.
  """
  def ended_planning_issue_ids_query do
    from(r in GoalRun,
      where: r.status == ^:ended and not is_nil(r.planning_issue_id),
      select: r.planning_issue_id
    )
  end

  @doc "True when any run, open or ended, points at this task as its planning task."
  def planning_issue?(issue_id) when is_binary(issue_id) do
    Repo.exists?(from(r in GoalRun, where: r.planning_issue_id == ^issue_id))
  end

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

  defp run_finish_effects(%GoalRun{} = run, actor) do
    # (1), (2) Independently clean captured work and planning ownership from one snapshot.
    stop_goal_tasks(run)

    # (3) Best-effort audit after commit; a lost callback can leave no ended audit row.
    effect(run, :audit, fn -> audit(run, "goal_run_ended", actor) end)

    # (4) Spec 5.6: the goal_run_ended message, at most one hand-over per eligible member (part 4).
    alert_ended(run)

    # (5) Home and Inbox show the ended run; run pages refresh.
    effect(run, :notify_changed, fn -> OwnerAttention.notify_changed(run.company_id) end)
    effect(run, :broadcast, fn -> broadcast(run) end)

    Logger.info("goal run ended",
      component: "goal_runs",
      company_id: run.company_id,
      goal_run_id: run.id,
      stop_reason: run.stop_reason
    )

    :ok
  end

  # Stops only captured goal-task ownership for the latest ended, unacknowledged
  # run within its 15-minute re-drive window, without touching goal-work wakes or
  # successor ownership. Part 4 calls the same helper to retry both cleanup paths.
  defp stop_goal_tasks(%GoalRun{} = run) do
    effect(run, :stop_goal_tasks, fn -> stop_captured_goal_tasks(run) end)
    :ok
  end

  defp stop_captured_goal_tasks(%GoalRun{} = run) do
    reason_text = "Hands-off run ended: " <> Atom.to_string(run.stop_reason)

    case snapshot_goal_tasks_for_stop(run) do
      {:ok, current, snapshots} ->
        Enum.each(snapshots, fn snap ->
          effect(current, :stop_issue_controller, fn ->
            stop_captured_controller(snap, reason_text)
          end)

          if snap.issue.id == current.planning_issue_id do
            effect(current, :cancel_planning_task, fn ->
              cancel_planning_task({current, snap})
            end)
          else
            effect(current, :cancel_orphan_task, fn ->
              cancel_captured_orphan(current, snap, reason_text)
            end)
          end
        end)

        :ok

      :ineligible ->
        :ok
    end
  end

  defp snapshot_goal_tasks_for_stop(%GoalRun{id: run_id, company_id: company_id}) do
    Repo.transaction(fn ->
      case lock_eligible_ended_run(company_id, run_id) do
        {:ok, current} ->
          planning_ids =
            if is_binary(current.planning_issue_id), do: [current.planning_issue_id], else: []

          issues =
            from(i in Issue,
              where:
                i.company_id == ^current.company_id and
                  i.goal_id == ^current.goal_id and
                  (i.status == ^:in_progress or
                     (i.id in ^planning_ids and i.status not in ^[:done, :cancelled])),
              order_by: [asc: i.id]
            )
            |> Repo.all()

          issue_ids = Enum.map(issues, & &1.id)

          run_ids_by_issue =
            if issue_ids == [] do
              %{}
            else
              from(r in Run,
                where:
                  r.company_id == ^current.company_id and
                    r.issue_id in ^issue_ids and
                    r.status in ^@active_run_statuses,
                order_by: [asc: r.id],
                select: {r.issue_id, r.id}
              )
              |> Repo.all()
              |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
            end

          snapshots =
            Enum.map(issues, fn issue ->
              %{
                issue: issue,
                pid: Orchestrator.whereis(issue.id),
                run_ids: Map.get(run_ids_by_issue, issue.id, [])
              }
            end)

          {:ok, current, snapshots}

        :ineligible ->
          :ineligible
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, _reason} -> :ineligible
    end
  end

  defp stop_captured_controller(%{pid: nil}, _reason_text), do: :ok

  defp stop_captured_controller(%{pid: pid, issue: issue, run_ids: run_ids}, reason_text)
       when is_pid(pid) do
    target_run_id = issue.checkout_run_id || if(length(run_ids) == 1, do: hd(run_ids), else: nil)

    cond do
      pid == self() and is_binary(issue.assignee_id) and is_binary(target_run_id) ->
        send(
          self(),
          {:stop_orchestrator_if_owner, issue.assignee_id, target_run_id,
           {:shutdown, reason_text}}
        )

        :ok

      is_binary(issue.assignee_id) and is_binary(target_run_id) ->
        case Orchestrator.stop_owned(
               pid,
               issue.assignee_id,
               target_run_id,
               {:shutdown, reason_text}
             ) do
          :ok -> :ok
          {:error, :not_running} -> :ok
          {:error, reason} -> {:error, reason}
        end

      true ->
        :ok
    end
  end

  defp cancel_captured_orphan(
         %GoalRun{} = run,
         %{issue: snap_issue, run_ids: snap_run_ids},
         reason_text
       ) do
    Repo.transaction(fn ->
      case lock_eligible_ended_run(run.company_id, run.id) do
        {:ok, current_run} ->
          current_issue =
            Issue
            |> where([i], i.id == ^snap_issue.id)
            |> lock("FOR UPDATE")
            |> Repo.one()

          if match?(%Issue{status: :in_progress}, current_issue) and
               same_issue_snapshot?(current_issue, snap_issue) do
            if cleanup_execution_stopped?(current_issue) do
              cancel_matched_issue_snapshot(current_run, current_issue, snap_run_ids, reason_text)
            else
              {:error, :cleanup_pending}
            end
          else
            :ok
          end

        :ineligible ->
          :ok
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp cleanup_execution_stopped?(%Issue{id: issue_id}) do
    controller = Orchestrator.whereis(issue_id)
    controller_alive? = is_pid(controller) and Process.alive?(controller)

    not controller_alive? and Cympho.AdapterSessions.owners_for_issue(issue_id) == {:ok, []}
  end

  defp cancel_matched_issue_snapshot(current_run, current_issue, snap_run_ids, reason_text) do
    with {:ok, active_runs} <- captured_active_runs(current_run, current_issue, snap_run_ids) do
      # Real heartbeat cancellation clears checkout ownership even if release fails.
      # Release first under this matched issue lock so a failure remains retryable.
      release_result =
        if active_runs == [] do
          :ok
        else
          Workspaces.cancel_and_release_for_issue(current_issue, %{
            reason: reason_text,
            run_id: current_issue.checkout_run_id,
            company_id: current_run.company_id
          })
        end

      with :ok <- release_result,
           :ok <- cancel_captured_runs(current_run, current_issue, active_runs) do
        case Repo.get(Issue, current_issue.id) do
          %Issue{status: :in_progress} = still_in_progress ->
            release_locked_issue(still_in_progress, active_runs == [], reason_text)

          _ ->
            :ok
        end
      end
    end
  end

  defp captured_active_runs(run, issue, snap_run_ids) do
    # The final window remains documented: a run inserted after this query and
    # before the status clear is not seen here; heartbeat creation is unchanged.
    active_runs =
      from(r in Run,
        where:
          r.company_id == ^run.company_id and r.issue_id == ^issue.id and
            r.status in ^@active_run_statuses,
        order_by: [asc: r.id]
      )
      |> Repo.all()

    if Enum.any?(active_runs, &(&1.id not in snap_run_ids)) do
      {:error, :cleanup_pending}
    else
      {:ok, active_runs}
    end
  end

  defp cancel_captured_runs(run, issue, active_runs) do
    # Cancelling the bound run clears checkout immediately. Cancel it last,
    # and only if every other captured heartbeat is terminal.
    active_runs
    |> Enum.sort_by(&{&1.id == issue.checkout_run_id, &1.id})
    |> Enum.reduce_while(:ok, fn heartbeat, :ok ->
      effect(run, :cancel_orphan_run, fn -> HeartbeatEngine.cancel_run(heartbeat) end)

      case Repo.get(Run, heartbeat.id) do
        %Run{status: status} when status in @active_run_statuses ->
          {:halt, {:error, :cleanup_pending}}

        _ ->
          {:cont, :ok}
      end
    end)
  end

  defp release_locked_issue(
         %Issue{checkout_run_id: run_id, assignee_id: agent_id} = issue,
         release_env?,
         reason_text
       )
       when is_binary(run_id) and is_binary(agent_id) do
    release_result =
      if release_env? do
        Workspaces.cancel_and_release_for_issue(issue, %{
          reason: reason_text,
          run_id: run_id,
          company_id: issue.company_id
        })
      else
        :ok
      end

    with :ok <- release_result do
      case Issues.clear_checkout_lock_for_run(issue.id, agent_id, run_id, :todo) do
        {:ok, _cleared} -> :ok
        {:error, :checkout_not_owned} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp release_locked_issue(
         %Issue{checkout_run_id: nil, checked_out_at: checked_out_at} = issue,
         release_env?,
         reason_text
       )
       when not is_nil(checked_out_at) do
    release_result =
      if release_env? do
        Workspaces.cancel_and_release_for_issue(issue, %{
          reason: reason_text,
          company_id: issue.company_id
        })
      else
        :ok
      end

    with :ok <- release_result do
      case Issues.release_unbound_checkout(issue, :todo) do
        {:ok, _released} -> :ok
        {:error, :checkout_conflict} -> :ok
      end
    end
  end

  defp release_locked_issue(
         %Issue{checkout_run_id: nil, checked_out_at: nil} = issue,
         release_env?,
         reason_text
       ) do
    release_result =
      if release_env? do
        Workspaces.cancel_and_release_for_issue(issue, %{
          reason: reason_text,
          company_id: issue.company_id
        })
      else
        :ok
      end

    with :ok <- release_result do
      case Issues.clear_checkout_lock(issue, :todo) do
        {:ok, _cleared} -> :ok
        {:error, :checkout_conflict} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp release_locked_issue(_issue, _release_env?, _reason_text), do: :ok

  defp same_issue_snapshot?(%Issue{} = cur, %Issue{} = snap) do
    cur.company_id == snap.company_id and
      cur.goal_id == snap.goal_id and
      cur.status == snap.status and
      cur.assignee_id == snap.assignee_id and
      cur.checkout_run_id == snap.checkout_run_id and
      cur.checked_out_at == snap.checked_out_at and
      cur.execution_workspace_id == snap.execution_workspace_id and
      cur.lock_version == snap.lock_version
  end

  # Stopping the captured controller releases its bound checkout in one write
  # (Issues.clear_checkout_lock_for_run/4): in progress -> to do, both checkout
  # fields cleared, lock version + 1. Planning cleanup accepts exactly that
  # release of its snapshot; any other change is skipped and left to a re-drive.
  defp released_planning_snapshot?(
         %Issue{} = cur,
         %Issue{status: :in_progress, checkout_run_id: bound} = snap
       )
       when is_binary(bound) do
    cur.status == :todo and is_nil(cur.checkout_run_id) and is_nil(cur.checked_out_at) and
      cur.lock_version == snap.lock_version + 1 and
      cur.company_id == snap.company_id and cur.goal_id == snap.goal_id and
      cur.assignee_id == snap.assignee_id and
      cur.execution_workspace_id == snap.execution_workspace_id
  end

  defp released_planning_snapshot?(_cur, _snap), do: false

  defp cancel_planning_task({%GoalRun{} = run, %{issue: snap_issue} = snap}) do
    Repo.transaction(fn ->
      case lock_eligible_ended_run(run.company_id, run.id) do
        {:ok, %GoalRun{planning_issue_id: issue_id} = current}
        when issue_id == snap_issue.id ->
          issue =
            Issue
            |> where([i], i.id == ^issue_id)
            |> lock("FOR UPDATE")
            |> Repo.one()

          if match?(%Issue{}, issue) and issue.status not in [:done, :cancelled] and
               (same_issue_snapshot?(issue, snap_issue) or
                  released_planning_snapshot?(issue, snap_issue)) do
            do_cancel_planning_issue(current, %{snap | issue: issue}, 1)
          else
            :ok
          end

        _ ->
          :ok
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp do_cancel_planning_issue(%GoalRun{} = run, %{issue: issue} = snap, retries_left) do
    # The caller holds company, goal-run and issue locks on every attempt.
    if cleanup_execution_stopped?(issue) do
      reason_text = "Hands-off run ended: " <> Atom.to_string(run.stop_reason)

      # A terminal transition clears checkout and ignores cleanup errors.
      # Prove release and captured cancellation before making this task terminal.
      with {:ok, active_runs} <- captured_active_runs(run, issue, snap.run_ids),
           :ok <-
             Workspaces.cancel_and_release_for_issue(issue, %{
               reason: reason_text,
               company_id: run.company_id,
               run_id: issue.checkout_run_id
             }),
           :ok <- cancel_captured_runs(run, issue, active_runs) do
        fresh = Repo.get!(Issue, issue.id)

        release_result =
          if fresh.status == :in_progress do
            release_locked_issue(fresh, false, reason_text)
          else
            :ok
          end

        with :ok <- release_result do
          fresh = Repo.get!(Issue, issue.id)

          if cleanup_execution_stopped?(fresh) do
            transition_planning_issue(run, %{snap | issue: fresh}, retries_left)
          else
            {:error, :cleanup_pending}
          end
        end
      end
    else
      {:error, :cleanup_pending}
    end
  end

  defp transition_planning_issue(%GoalRun{} = run, %{issue: issue} = snap, retries_left) do
    # Cancelling this planning issue cancels its pending/running wakes, as for any
    # cancelled issue. Goal-work wakes are not touched by finish.
    case Issues.transition_issue(issue, :cancelled) do
      {:ok, _cancelled} ->
        :ok

      {:error, %Ecto.Changeset{} = changeset} when retries_left > 0 ->
        if stale_changeset?(changeset) do
          case Repo.get(Issue, issue.id) do
            %Issue{company_id: c, goal_id: g, status: s} = fresh
            when c == run.company_id and g == run.goal_id and s not in [:done, :cancelled] ->
              if same_issue_snapshot?(fresh, issue) do
                do_cancel_planning_issue(run, %{snap | issue: fresh}, retries_left - 1)
              else
                :ok
              end

            %Issue{status: s} when s in [:done, :cancelled] ->
              :ok

            _ ->
              :ok
          end
        else
          log_planning_cancel_failure(run, issue.id, changeset.errors)
        end

      {:error, reason} ->
        log_planning_cancel_failure(run, issue.id, reason)
    end
  end

  defp log_planning_cancel_failure(%GoalRun{} = run, issue_id, reason) do
    Logger.warning("goal run planning task not cancelled",
      component: "goal_runs",
      company_id: run.company_id,
      goal_run_id: run.id,
      issue_id: issue_id,
      error: inspect(reason)
    )

    :ok
  end

  defp stale_changeset?(%Ecto.Changeset{errors: errors}) do
    Enum.any?(errors, fn
      {_field, {_msg, opts}} -> Keyword.get(opts, :stale) == true
      _ -> false
    end)
  end

  defp lock_company_and_run(company_id, run_id) do
    # Company is a mutex: FOR UPDATE also blocks FK inserts referencing it and
    # deadlocks with an issue-lock holder inserting such a row (PostgreSQL 17.11).
    # FOR NO KEY UPDATE still excludes another locker without blocking FK KEY SHARE.
    company =
      Company
      |> where([c], c.id == ^company_id)
      |> lock("FOR NO KEY UPDATE")
      |> Repo.one()

    run =
      GoalRun
      |> where([r], r.id == ^run_id and r.company_id == ^company_id)
      |> lock("FOR UPDATE")
      |> Repo.one()

    {company, run}
  end

  defp lock_eligible_ended_run(company_id, run_id) do
    case lock_company_and_run(company_id, run_id) do
      {%Company{}, %GoalRun{status: :ended, acknowledged_at: nil, ended_at: ended_at} = current}
      when not is_nil(ended_at) ->
        if DateTime.diff(utc_now(), ended_at) <= @redrive_window_seconds and
             not newer_run_exists?(current) do
          {:ok, current}
        else
          :ineligible
        end

      _ ->
        :ineligible
    end
  end

  defp newer_run_exists?(%GoalRun{} = run) do
    from(n in GoalRun,
      where:
        n.goal_id == ^run.goal_id and
          (n.started_at > ^run.started_at or
             (n.started_at == ^run.started_at and n.inserted_at > ^run.inserted_at)),
      select: 1
    )
    |> Repo.exists?()
  end

  defp filter_expected(query, expected, allowed_fields) do
    Enum.reduce(expected, query, fn {field, value}, acc ->
      unless field in allowed_fields do
        raise ArgumentError, "unsupported expected field: #{inspect(field)}"
      end

      filter_nullable(acc, field, value)
    end)
  end

  defp filter_nullable(query, field, nil), do: where(query, [r], is_nil(field(r, ^field)))
  defp filter_nullable(query, field, value), do: where(query, [r], field(r, ^field) == ^value)

  # One outside effect; log a returned error, exception or exit and run the next effect.
  defp effect(%GoalRun{} = run, step, fun) do
    case fun.() do
      {:error, reason} ->
        Logger.warning("goal run effect failed",
          component: "goal_runs",
          company_id: run.company_id,
          goal_run_id: run.id,
          step: step,
          error: inspect(reason)
        )

        :ok

      _other ->
        :ok
    end
  rescue
    error ->
      Logger.warning("goal run effect failed",
        component: "goal_runs",
        company_id: run.company_id,
        goal_run_id: run.id,
        step: step,
        error: Exception.message(error)
      )

      :ok
  catch
    :exit, reason ->
      Logger.warning("goal run effect exited",
        component: "goal_runs",
        company_id: run.company_id,
        goal_run_id: run.id,
        step: step,
        error: inspect(reason)
      )

      :ok
  end

  # Inside the CEO's action batch, outside effects wait for the commit.
  defp after_commit(fun) do
    if Process.get(:cympho_agent_actions_defer_terminal_effects, false) do
      HeartbeatEngine.defer_post_commit(fun)
    else
      fun.()
    end

    :ok
  end

  defp broadcast(%GoalRun{id: id, company_id: company_id}) do
    Cympho.PubSubGuard.company_broadcast(company_id, "goal_runs", {:goal_run_changed, id})
  end

  defp audit(%GoalRun{} = run, event_type, actor) do
    {actor_type, actor_id} = audit_actor(actor)

    attrs = %{
      company_id: run.company_id,
      event_type: event_type,
      actor_type: actor_type,
      actor_id: actor_id,
      resource_type: "goal",
      resource_id: run.goal_id,
      payload: audit_payload(run)
    }

    case AuditTrail.record_event(attrs) do
      {:ok, _event} ->
        :ok

      {:error, changeset} ->
        Logger.warning("goal run audit row not written",
          component: "goal_runs",
          company_id: run.company_id,
          goal_run_id: run.id,
          event_type: event_type,
          error: inspect(changeset.errors)
        )

        :ok
    end
  end

  defp audit_actor({:user, id}) when is_binary(id), do: {"user", id}
  defp audit_actor({:agent, id}) when is_binary(id), do: {"agent", id}
  defp audit_actor(_system), do: {"system", @system_actor_id}

  defp audit_payload(%GoalRun{} = run) do
    %{
      "run_id" => run.id,
      "status" => Atom.to_string(run.status),
      "stop_reason" => run.stop_reason && Atom.to_string(run.stop_reason),
      "max_agents" => run.max_agents,
      "max_runs" => run.max_runs,
      "spend_limit_usd" => Decimal.to_string(run.spend_limit_usd, :normal),
      "stop_on" => DateTime.to_iso8601(run.stop_on)
    }
  end

  defp summary_set(nil), do: []
  defp summary_set(text) when is_binary(text), do: [summary: cut_bytes(text, @summary_max_bytes)]

  defp cut_bytes(text, max) when byte_size(text) <= max, do: text
  defp cut_bytes(text, max), do: text |> binary_part(0, max) |> drop_partial_char()

  defp drop_partial_char(bin) do
    if String.valid?(bin),
      do: bin,
      else: drop_partial_char(binary_part(bin, 0, byte_size(bin) - 1))
  end

  defp write_status(id, company_id, expected, set, error) do
    from(r in GoalRun,
      where: r.id == ^id and r.company_id == ^company_id and r.status == ^expected,
      select: r
    )
    |> Repo.update_all(set: set)
    |> case do
      {1, [run]} -> {:ok, run}
      {0, []} -> {:error, error}
    end
  end

  defp lock_and_acknowledge(company_id, id, now) do
    case Repo.transaction(fn ->
           case lock_company_and_run(company_id, id) do
             {%Company{}, %GoalRun{status: :ended, acknowledged_at: nil} = current} ->
               from(r in GoalRun,
                 where:
                   r.id == ^current.id and r.company_id == ^company_id and r.status == ^:ended and
                     is_nil(r.acknowledged_at),
                 select: r
               )
               |> Repo.update_all(set: [acknowledged_at: now, updated_at: now])
               |> case do
                 {1, [acknowledged]} -> {:ok, acknowledged}
                 {0, []} -> {:error, :not_ended}
               end

             _ ->
               {:error, :not_ended}
           end
         end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp authorize(user, company_id) do
    if manager?(user, company_id), do: :ok, else: {:error, :forbidden}
  end

  defp manager?(%{id: user_id}, company_id) when is_binary(user_id) and is_binary(company_id),
    do: CompanyRBAC.manager?(user_id, company_id)

  defp manager?(_user, _company_id), do: false

  # Contract C.7: part 2 adds the planner's handle_info for this message;
  # until then the planner's catch-all drops it.
  defp kick_planner(company_id) do
    case Process.whereis(Cympho.Orchestrator.BacklogPlanner) do
      nil ->
        :ok

      pid ->
        send(pid, {:plan_company, company_id})
        :ok
    end
  end

  defp do_start(%Goal{} = goal, user, attrs) do
    now = utc_now()

    base = %GoalRun{
      company_id: goal.company_id,
      goal_id: goal.id,
      started_by_user_id: user.id,
      status: :running,
      started_at: now,
      idle_since: now,
      last_ticked_at: now
    }

    changeset = start_changeset(base, goal, attrs, now)

    with {:ok, _checked} <- Ecto.Changeset.apply_action(changeset, :insert),
         {:ok, observed_ceo, resume?} <- ceo_for_start(goal.company_id),
         {:ok, {run, acknowledged, resumed_ceo}} <-
           insert_run(base, goal, user, attrs, observed_ceo, resume?) do
      after_start(run, acknowledged, resumed_ceo, user)
      {:ok, run}
    end
  end

  defp pre_ceo_blocker(%Goal{} = goal, user) do
    [
      fn -> if active_mission?(goal), do: nil, else: :not_active_mission end,
      fn -> if manager?(user, goal.company_id), do: nil, else: :forbidden end,
      fn -> if activation_enabled?(), do: nil, else: :goal_runs_off end,
      fn ->
        case company_active?(goal.company_id) do
          nil -> :not_active_mission
          true -> nil
          false -> :company_paused
        end
      end,
      fn -> open_run_blocker(goal.company_id) end,
      fn -> if stops_running?(), do: nil, else: :agents_off end
    ]
    |> Enum.find_value(& &1.())
  end

  defp ceo_for_start(company_id) do
    case ceo(company_id) do
      {:error, :not_found} ->
        {:error, :no_ceo}

      {:ok, ceo} ->
        cond do
          not is_nil(breaker_pause_kind(ceo)) -> {:ok, ceo, true}
          paused?(ceo) -> {:error, {:ceo_paused, ceo}}
          true -> {:ok, ceo, false}
        end
    end
  end

  defp start_changeset(%GoalRun{} = base, %Goal{} = goal, attrs, now) do
    seats = seats_filled(goal.company_id)

    base
    |> GoalRun.limits_changeset(start_params(attrs, now))
    |> Ecto.Changeset.validate_number(:max_agents,
      greater_than_or_equal_to: seats,
      message: "must be at least %{number}, the seats filled today"
    )
    |> validate_stop_on(now)
    |> validate_headroom(goal.company_id && company_headroom(goal.company_id))
  end

  defp start_params(attrs, now) do
    attrs
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.update("stop_on", nil, &stop_on_param(&1, now))
  end

  defp stop_on_param(%Date{} = date, now),
    do: DateTime.new!(date, DateTime.to_time(now), "Etc/UTC")

  defp stop_on_param(value, now) when is_binary(value) do
    case Date.from_iso8601(String.trim(value)) do
      {:ok, date} -> stop_on_param(date, now)
      {:error, _reason} -> value
    end
  end

  defp stop_on_param(value, _now), do: value

  defp validate_stop_on(changeset, now) do
    Ecto.Changeset.validate_change(changeset, :stop_on, fn :stop_on, stop_on ->
      if DateTime.compare(stop_on, now) == :gt, do: [], else: [stop_on: "must be in the future"]
    end)
  end

  defp validate_headroom(changeset, nil), do: changeset

  # An amount the limits check already refused is not compared: rounding an
  # amount such as 1e400 for the message raises.
  defp validate_headroom(changeset, %{left: left, days: days}) do
    if Keyword.has_key?(changeset.errors, :spend_limit_usd) do
      changeset
    else
      Ecto.Changeset.validate_change(changeset, :spend_limit_usd, fn :spend_limit_usd, spend ->
        if Decimal.gt?(spend, left) do
          [
            spend_limit_usd:
              "is $#{money(spend)}, more than the $#{money(left)} left of the company's own limit for #{days} days"
          ]
        else
          []
        end
      end)
    end
  end

  defp money(%Decimal{} = amount), do: amount |> Decimal.round(2) |> Decimal.to_string(:normal)

  defp insert_run(base, %Goal{} = goal, user, attrs, %Agent{} = observed_ceo, resume?) do
    Repo.transaction(fn ->
      company =
        Company
        |> where([c], c.id == ^goal.company_id)
        |> lock("FOR NO KEY UPDATE")
        |> Repo.one()

      if is_nil(company), do: Repo.rollback(:not_active_mission)

      recheck_mutable_blockers!(goal, company, user)

      # The run's clock: read under the company lock, after the recheck saw no
      # open run, so no start of this company and no end of this goal is later.
      now = utc_now()
      ensure_later_start!(goal, now)

      locked_base = %{base | started_at: now, idle_since: now, last_ticked_at: now}
      locked_changeset = start_changeset(locked_base, goal, attrs, now)

      run =
        case Ecto.Changeset.apply_action(locked_changeset, :insert) do
          {:ok, _checked} ->
            case Repo.insert(locked_changeset) do
              {:ok, run} -> run
              {:error, failed} -> Repo.rollback({:insert_failed, failed})
            end

          {:error, failed_changeset} ->
            Repo.rollback({:changeset, failed_changeset})
        end

      acknowledged = acknowledge_older_runs(goal, run.id, now)
      resumed_ceo = verify_or_resume_ceo!(run, observed_ceo, resume?)
      {run, acknowledged, resumed_ceo}
    end)
    |> case do
      {:ok, result} ->
        {:ok, result}

      {:error, {:changeset, %Ecto.Changeset{} = failed}} ->
        {:error, failed}

      {:error, {:insert_failed, %Ecto.Changeset{} = failed}} ->
        lost_race(goal.company_id, failed)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp recheck_mutable_blockers!(%Goal{} = goal, %Company{} = company, user) do
    cond do
      not active_mission?(goal) -> Repo.rollback(:not_active_mission)
      not manager?(user, company.id) -> Repo.rollback(:forbidden)
      not activation_enabled?() -> Repo.rollback(:goal_runs_off)
      not Companies.active?(company) -> Repo.rollback(:company_paused)
      open = open_run_blocker(company.id) -> Repo.rollback(open)
      not stops_running?() -> Repo.rollback(:agents_off)
      true -> :ok
    end
  end

  defp ensure_later_start!(%Goal{id: goal_id, company_id: company_id}, now) do
    not_later =
      from(r in GoalRun,
        where:
          r.company_id == ^company_id and
            (r.started_at >= ^now or
               (r.goal_id == ^goal_id and r.status == ^:ended and r.ended_at >= ^now))
      )

    if Repo.exists?(not_later), do: Repo.rollback(:start_too_soon)
  end

  defp acknowledge_older_runs(%Goal{id: goal_id, company_id: company_id}, run_id, now) do
    {_count, runs} =
      from(r in GoalRun,
        where:
          r.company_id == ^company_id and r.goal_id == ^goal_id and
            r.id != ^run_id and r.status == ^:ended and
            is_nil(r.acknowledged_at),
        select: r
      )
      |> Repo.update_all(set: [acknowledged_at: now, updated_at: now])

    runs
  end

  # Another start won the unique index between start_blocker/2 and the insert.
  defp lost_race(company_id, %Ecto.Changeset{} = failed) do
    with true <- Keyword.has_key?(failed.errors, :company_id),
         %GoalRun{} = open <- active_run(company_id, preload: [:goal]) do
      {:error, {:run_open, open}}
    else
      _ -> {:error, failed}
    end
  end

  defp verify_or_resume_ceo!(%GoalRun{} = run, %Agent{} = observed_ceo, true) do
    observed_id = observed_ceo.id

    with {:ok, resumed_ceo} <- resume_breaker_agent(run, observed_ceo),
         {:ok, %Agent{id: ^observed_id}} <- ceo(run.company_id) do
      resumed_ceo
    else
      _ -> Repo.rollback(:stale_state)
    end
  end

  defp verify_or_resume_ceo!(%GoalRun{} = run, %Agent{} = observed_ceo, false) do
    locked =
      Agent
      |> where([a], a.id == ^observed_ceo.id and a.company_id == ^run.company_id)
      |> lock("FOR UPDATE")
      |> Repo.one()

    with %Agent{} <- locked,
         false <- paused?(locked),
         {:ok, %Agent{id: current_id}} when current_id == observed_ceo.id <- ceo(run.company_id) do
      nil
    else
      _ -> Repo.rollback(:stale_state)
    end
  end

  # Shared inside GoalRuns (called by Start and Part 5 bounded recovery) while
  # the caller already holds the company/goal-run transaction. Decide eligibility
  # from the locked row, matching the observed pause's timestamp and reason;
  # unrelated runtime config and reasoning edits do not make that pause stale.
  defp resume_breaker_agent(%GoalRun{} = run, %Agent{} = observed) do
    if is_nil(breaker_pause_kind(observed)) or observed.company_id != run.company_id do
      {:error, :stale_state}
    else
      running? =
        Repo.exists?(
          from(r in GoalRun,
            where: r.id == ^run.id and r.company_id == ^run.company_id and r.status == ^:running
          )
        )

      if running? do
        locked =
          Agent
          |> where([a], a.id == ^observed.id and a.company_id == ^run.company_id)
          |> lock("FOR UPDATE")
          |> Repo.one()

        with %Agent{} <- locked,
             true <- locked.company_id == run.company_id,
             false <- is_nil(breaker_pause_kind(locked)),
             true <- locked.paused_at == observed.paused_at,
             true <- locked.pause_reason == observed.pause_reason do
          now = utc_now()

          Agent
          |> where([a], a.id == ^locked.id and a.company_id == ^locked.company_id)
          |> select([a], a)
          |> Repo.update_all(
            set: [
              status: :idle,
              governance_status: "active",
              governance_reasoning: nil,
              paused_at: nil,
              pause_reason: nil,
              paused_by_user_id: nil,
              updated_at: now
            ]
          )
          |> case do
            {1, [agent]} -> {:ok, agent}
            {0, []} -> {:error, :stale_state}
          end
        else
          _ -> {:error, :stale_state}
        end
      else
        {:error, :stale_state}
      end
    end
  end

  defp publish_resumed_agent(%Agent{} = agent) do
    PubSubGuard.company_broadcast(agent.company_id, "agents", {:agent_updated, agent})
    OwnerAttention.notify_changed(agent.company_id)
  end

  defp after_start(%GoalRun{} = run, acknowledged, resumed_ceo, user) do
    if resumed_ceo do
      effect(run, :publish_resumed_ceo, fn -> publish_resumed_agent(resumed_ceo) end)
    end

    Enum.each(acknowledged, fn ack ->
      effect(ack, :audit_acknowledged, fn ->
        audit(ack, "goal_run_acknowledged", {:user, user.id})
      end)
    end)

    effect(run, :audit_started, fn -> audit(run, "goal_run_started", {:user, user.id}) end)
    effect(run, :notify_changed, fn -> OwnerAttention.notify_changed(run.company_id) end)

    Enum.each(acknowledged, fn ack ->
      effect(ack, :broadcast_acknowledged, fn -> broadcast(ack) end)
    end)

    effect(run, :broadcast, fn -> broadcast(run) end)
    effect(run, :kick_planner, fn -> kick_planner(run.company_id) end)

    Logger.info("goal run started",
      component: "goal_runs",
      company_id: run.company_id,
      goal_run_id: run.id
    )
  end

  defp active_mission?(%Goal{company_id: company_id, id: id}) do
    match?(
      {:ok, %Goal{goal_type: :mission, status: "active"}},
      Goals.get_company_goal(company_id, id)
    )
  end

  defp company_active?(company_id) do
    case Repo.get(Company, company_id) do
      nil -> nil
      company -> Companies.active?(company)
    end
  end

  defp open_run_blocker(company_id) do
    case active_run(company_id, preload: [:goal]) do
      %GoalRun{} = run -> {:run_open, run}
      nil -> nil
    end
  end

  defp stops_running? do
    Process.whereis(Cympho.HeartbeatEngine.Watchdog) != nil and
      Process.whereis(Cympho.Orchestrator.BacklogPlanner) != nil and
      Dispatcher.enabled?() == true and
      delegates_to_dispatcher?()
  end

  # Same read as the private AgentHeartbeat.delegate_to_dispatcher?/0.
  defp delegates_to_dispatcher? do
    :cympho
    |> Application.get_env(:agent_heartbeat, [])
    |> Keyword.get(:delegate_to_dispatcher, true)
  end

  defp paused?(%Agent{status: status, governance_status: governance_status}),
    do: status == :paused or governance_status == "paused"

  # ── Bounded recovery ──

  # Spec 5.7 and contract A.4. A provider pause waits 15 minutes, then 1 hour,
  # then 4 hours, then every 4 hours, and is never counted against a bound.
  # Another breaker pause waits 15 minutes, at most 3 times per agent in this
  # run's rolling 24-hour window.
  @resume_provider_steps_minutes [15, 60, 240]
  @resume_breaker_wait_minutes 15
  @resume_breaker_bound 3
  @resume_window_seconds 24 * 60 * 60
  @resume_provider_limit_seconds 24 * 60 * 60

  @doc """
  Estimates when this agent is eligible for auto-resume as of `now`. A past
  timestamp is already due; `nil` means there is no current estimate.

  An eligible breaker pause in the same company can have an estimate on a
  running or paused run, but only a running run may lift it. The delay starts
  at `paused_at`, or `updated_at` for a legacy row with no `paused_at`.
  A provider waits 15 minutes, then 1 hour, then 4 hours without a bound.
  Other breakers wait 15 minutes, with no estimate after 3 breaker resumes.
  Count only this run's stamps for this agent and kind: `now - 24h < stamp <= now`.

  Estimates can change as stamps expire. For a noon pause with one provider
  resume yesterday at 12:01, the noon lookup gives 13:00; at 12:02 it gives 12:15.
  """
  @spec next_resume_at(GoalRun.t(), Agent.t(), DateTime.t()) :: DateTime.t() | nil
  def next_resume_at(run, agent, now \\ DateTime.utc_now())

  def next_resume_at(
        %GoalRun{status: status, company_id: company_id} = run,
        %Agent{company_id: company_id} = agent,
        now
      )
      when status in [:running, :paused] and not is_nil(company_id) do
    paused_at = agent.paused_at || agent.updated_at

    case breaker_pause_kind(agent) do
      :provider ->
        minutes = resume_provider_step(resume_count(run, agent.id, "provider", now))
        DateTime.add(paused_at, minutes * 60, :second)

      :breaker ->
        if resume_count(run, agent.id, "breaker", now) >= @resume_breaker_bound do
          nil
        else
          DateTime.add(paused_at, @resume_breaker_wait_minutes * 60, :second)
        end

      nil ->
        nil
    end
  end

  def next_resume_at(%GoalRun{}, %Agent{}, _now), do: nil

  @doc """
  The earliest provider eligibility estimate in the run's company at `now`,
  including temporary agents. Returns `nil` when none currently has an estimate.
  """
  @spec provider_wait_until(GoalRun.t(), DateTime.t()) :: DateTime.t() | nil
  def provider_wait_until(%GoalRun{} = run, now \\ DateTime.utc_now()) do
    run.company_id
    |> resume_paused_agents()
    |> Enum.filter(fn {_agent, kind} -> kind == :provider end)
    |> Enum.map(fn {agent, _kind} -> next_resume_at(run, agent, now) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.min(DateTime, fn -> nil end)
  end

  # Paused agents of the company that auto-resume may lift, with their kind.
  defp resume_paused_agents(company_id) do
    company_id
    |> Agents.list_paused_agents()
    |> Enum.flat_map(fn agent ->
      case breaker_pause_kind(agent) do
        nil -> []
        kind -> [{agent, kind}]
      end
    end)
  end

  defp resume_provider_step(count),
    do: Enum.at(@resume_provider_steps_minutes, count, List.last(@resume_provider_steps_minutes))

  defp resume_count(%GoalRun{auto_resumes: auto_resumes}, agent_id, kind, now) do
    (auto_resumes || %{})
    |> Map.get(agent_id, %{})
    |> Map.get(kind, [])
    |> Enum.count(fn
      stamp when is_binary(stamp) ->
        case DateTime.from_iso8601(stamp) do
          {:ok, at, _offset} -> DateTime.compare(at, now) != :gt and resume_recent?(at, now)
          _error -> false
        end

      _stamp ->
        false
    end)
  end

  # Task 5.7 trims stored strings by expiry only: a newer committed stamp must survive.
  defp resume_recent?(stamp, now) when is_binary(stamp) do
    case DateTime.from_iso8601(stamp) do
      {:ok, at, _offset} -> resume_recent?(at, now)
      _error -> false
    end
  end

  defp resume_recent?(%DateTime{} = at, now) do
    cutoff = DateTime.add(now, -@resume_window_seconds, :second)
    DateTime.compare(at, cutoff) == :gt
  end

  defp resume_recent?(_stamp, _now), do: false

  @doc """
  Tick step 8 for a running run (spec 5.7). Ends the run as
  `:ceo_unrecoverable` when the selected CEO is breaker-paused with its 3 resumes
  used, or as `:provider_limit` when an agent waits on the provider and no agent
  run on a goal task has completed for at least 24 hours. A lost finish claim
  returns `:skipped` without lifting a pause. Otherwise attempts the due breaker
  pauses; each lift and its `auto_resumes` stamp commit together, with best-effort
  publications after commit. Never lifts a person's, a budget or a company pause.
  Returns `:skipped` unless the company is active and the run is `:running`.
  """
  @spec auto_resume(GoalRun.t(), DateTime.t()) ::
          :ok | :skipped | {:ended, :ceo_unrecoverable | :provider_limit}
  def auto_resume(%GoalRun{id: id, company_id: company_id}, now \\ DateTime.utc_now()) do
    now = DateTime.truncate(now, :second)

    with %GoalRun{status: :running} = run <- Repo.get_by(GoalRun, id: id, company_id: company_id),
         %Company{} = company <- Repo.get(Company, company_id),
         true <- Companies.active?(company) do
      resume_running(run, now)
    else
      _inactive_or_not_running -> :skipped
    end
  end

  defp resume_running(run, now) do
    paused = resume_paused_agents(run.company_id)

    if resume_stop_reason(run, paused, now) do
      resume_finish(run.company_id, run.id, now)
    else
      resume_due_agents(run, paused, now)
    end
  end

  defp resume_stop_reason(run, paused, now) do
    cond do
      resume_ceo_spent?(run, paused, now) -> :ceo_unrecoverable
      resume_provider_starved?(run, paused, now) -> :provider_limit
      true -> nil
    end
  end

  defp resume_ceo_spent?(run, paused, now) do
    case ceo(run.company_id) do
      {:ok, ceo} ->
        Enum.any?(paused, fn {agent, kind} ->
          agent.id == ceo.id and kind == :breaker and is_nil(next_resume_at(run, agent, now))
        end)

      {:error, :not_found} ->
        false
    end
  end

  defp resume_provider_starved?(run, paused, now) do
    Enum.any?(paused, fn {_agent, kind} -> kind == :provider end) and
      DateTime.diff(now, resume_last_goal_completion(run), :second) >=
        @resume_provider_limit_seconds
  end

  # The newest completed agent run on a goal task since the run started, or
  # the run's start when there is none.
  defp resume_last_goal_completion(run) do
    from(r in Run,
      join: i in Issue,
      on: i.id == r.issue_id,
      where:
        r.company_id == ^run.company_id and i.company_id == ^run.company_id and
          i.goal_id == ^run.goal_id,
      where: r.status in ["completed", "succeeded"] and not is_nil(r.completed_at),
      where: r.completed_at >= ^run.started_at,
      select: max(r.completed_at)
    )
    |> Repo.one()
    |> Kernel.||(run.started_at)
  end

  defp resume_finish(company_id, id, now) do
    previous_marker = Process.get(:cympho_agent_actions_defer_terminal_effects, :absent)
    previous_effects = HeartbeatEngine.deferred_terminal_effects_snapshot()
    HeartbeatEngine.clear_deferred_terminal_effects()
    Process.put(:cympho_agent_actions_defer_terminal_effects, true)

    {result, effects} =
      try do
        result =
          Repo.transaction(fn ->
            with {%Company{} = company, %GoalRun{status: :running} = current} <-
                   lock_company_and_run(company_id, id),
                 true <- Companies.active?(company),
                 reason when not is_nil(reason) <-
                   resume_stop_reason(current, resume_paused_agents(company_id), now) do
              expected = [
                status: :running,
                paused_at: current.paused_at,
                idle_since: current.idle_since,
                last_ticked_at: current.last_ticked_at,
                zero_progress_cycles: current.zero_progress_cycles
              ]

              case finish(current, reason, expected: expected) do
                {:ok, _ended} -> {:ended, reason}
                {:error, _already_ended_or_stale} -> :skipped
              end
            else
              _lost_guard_or_no_reason -> :skipped
            end
          end)

        {result, HeartbeatEngine.deferred_terminal_effects_snapshot()}
      after
        HeartbeatEngine.restore_deferred_terminal_effects(previous_effects)
        resume_restore_defer_marker(previous_marker)
      end

    case result do
      {:ok, {:ended, _reason} = ended} ->
        if previous_marker == true do
          # An outer action transaction owns the eventual commit/rollback.
          HeartbeatEngine.restore_deferred_terminal_effects(
            Map.merge(previous_effects, effects, fn _key, outer, inner -> inner ++ outer end)
          )
        else
          HeartbeatEngine.restore_deferred_terminal_effects(effects)

          try do
            HeartbeatEngine.flush_deferred_terminal_effects()
          after
            HeartbeatEngine.restore_deferred_terminal_effects(previous_effects)
          end
        end

        ended

      _skipped_or_error ->
        :skipped
    end
  end

  defp resume_restore_defer_marker(:absent),
    do: Process.delete(:cympho_agent_actions_defer_terminal_effects)

  defp resume_restore_defer_marker(value),
    do: Process.put(:cympho_agent_actions_defer_terminal_effects, value)

  defp resume_due_agents(run, paused, now) do
    due_candidates =
      Enum.filter(paused, fn {agent, _kind} ->
        case next_resume_at(run, agent, now) do
          %DateTime{} = due -> DateTime.compare(due, now) != :gt
          nil -> false
        end
      end)

    case due_candidates do
      [] ->
        company =
          from(r in GoalRun,
            join: c in Company,
            on: c.id == r.company_id,
            where: r.id == ^run.id and r.company_id == ^run.company_id and r.status == ^:running,
            select: c
          )
          |> Repo.one()

        if Companies.active?(company), do: :ok, else: :skipped

      candidates ->
        Enum.reduce_while(candidates, :ok, fn {agent, _kind}, :ok ->
          case resume_one_agent(run.id, run.company_id, agent.id, now) do
            :resumed -> {:cont, :ok}
            :skip_agent -> {:cont, :ok}
            :stop_run -> {:halt, :skipped}
          end
        end)
    end
  end

  defp resume_one_agent(run_id, company_id, agent_id, now) do
    tx_result =
      Repo.transaction(fn ->
        with {%Company{} = company, %GoalRun{status: :running} = current_run} <-
               lock_company_and_run(company_id, run_id),
             true <- Companies.active?(company) do
          with %Agent{} = fresh_agent <- Repo.get_by(Agent, id: agent_id, company_id: company_id),
               kind when kind in [:provider, :breaker] <- breaker_pause_kind(fresh_agent),
               %DateTime{} = due <- next_resume_at(current_run, fresh_agent, now),
               true <- DateTime.compare(due, now) != :gt,
               {:ok, resumed_agent} <- resume_breaker_agent(current_run, fresh_agent) do
            auto_resumes =
              resume_append_stamp(current_run.auto_resumes, fresh_agent.id, kind, now)

            from(r in GoalRun,
              where:
                r.id == ^current_run.id and r.company_id == ^company_id and
                  r.status == ^:running
            )
            |> Repo.update_all(set: [auto_resumes: auto_resumes])
            |> case do
              {1, _} -> {:resumed, resumed_agent, kind}
              {0, _} -> Repo.rollback(:stop_run)
            end
          else
            _stale_or_changed -> :skip_agent
          end
        else
          _inactive_or_not_running -> :stop_run
        end
      end)

    case tx_result do
      {:ok, {:resumed, resumed_agent, kind}} ->
        after_commit(fn ->
          Logger.info("goal run lifted a breaker pause",
            component: "goal_runs",
            company_id: company_id,
            agent_id: resumed_agent.id,
            goal_run_id: run_id,
            kind: kind
          )

          publish_resumed_agent_safely(resumed_agent, run_id)
        end)

        :resumed

      {:ok, refusal} when refusal in [:skip_agent, :stop_run] ->
        refusal

      {:error, :stop_run} ->
        :stop_run
    end
  end

  defp publish_resumed_agent_safely(agent, run_id) do
    company_id = agent.company_id

    publications = [
      fn -> PubSubGuard.company_broadcast(company_id, "agents", {:agent_updated, agent}) end,
      fn -> OwnerAttention.notify_changed(company_id) end
    ]

    Enum.each(publications, fn publish ->
      try do
        publish.()
      catch
        kind, reason ->
          Logger.warning("goal run auto_resume broadcast failed",
            component: "goal_runs",
            company_id: company_id,
            agent_id: agent.id,
            goal_run_id: run_id,
            error: Exception.format(kind, reason)
          )
      end
    end)
  end

  # Stored times trimmed to 24 hours, plus one stamp for the resumed agent
  # (contract B.2 write rule).
  defp resume_append_stamp(auto_resumes, agent_id, kind, now) do
    stamp = DateTime.to_iso8601(now)
    key = Atom.to_string(kind)

    auto_resumes
    |> resume_trim(now)
    |> Map.update(agent_id, %{key => [stamp]}, fn entry ->
      Map.update(entry, key, [stamp], &(&1 ++ [stamp]))
    end)
  end

  defp resume_trim(auto_resumes, now) do
    (auto_resumes || %{})
    |> Enum.map(fn {agent_id, entry} -> {agent_id, resume_trim_entry(entry, now)} end)
    |> Enum.reject(fn {_agent_id, entry} -> entry == %{} end)
    |> Map.new()
  end

  defp resume_trim_entry(entry, now) do
    # Count only through now (5.6), but an earlier sweep must not delete newer stamps.
    entry
    |> Enum.map(fn {kind, stamps} -> {kind, Enum.filter(stamps, &resume_recent?(&1, now))} end)
    |> Enum.reject(fn {_kind, stamps} -> stamps == [] end)
    |> Map.new()
  end

  # ── Tick and alerts ──
  #
  # Part 4: `tick_all/1` sweeps runs and `tick/2` ticks one run (spec 5.5).
  # `flush_end_alerts/0` hands over queued end messages after Orchestrator
  # settles the turn (spec 5.6).

  @end_alerts_key :cympho_goal_run_end_alerts

  @doc false
  def flush_end_alerts do
    case Process.delete(@end_alerts_key) do
      ids when is_list(ids) ->
        # Key deleted first so alert_ended/1 sends immediately and cannot requeue.
        ids
        |> Enum.reverse()
        |> Enum.uniq()
        |> Enum.each(&alert_ended/1)

      _ ->
        :ok
    end
  end

  # Spec 5.5 values (judgement values, spec A49; the soak, item 1.18, decides
  # whether any needs a config override).
  @tick_gap_seconds 10 * 60
  # All company-policy hard stops use this prefix, regardless of period. By
  # spec, a manual reason beginning with the same text is classified identically.
  @tick_budget_stop_prefix "Budget hard stop"
  @tick_stall_seconds 180 * 60
  @tick_zero_progress_stop 2
  @tick_warning_percent 80

  @doc """
  Ticks every open run, and every run that ended in the last 15 minutes and
  is not acknowledged (the re-drive, spec 5.6). Called by the Watchdog's
  `:goal_run_tick`, which asks for a sweep every 60 seconds. Each run has
  its own rescue and catch, so one failing run is logged and the others are
  still ticked.
  """
  @spec tick_all(DateTime.t()) :: :ok
  def tick_all(now \\ DateTime.utc_now()) do
    now = DateTime.truncate(now, :second)
    redrive_from = DateTime.add(now, -@redrive_window_seconds, :second)

    from(r in GoalRun,
      where:
        r.status in [:running, :paused] or
          (r.status == :ended and is_nil(r.acknowledged_at) and r.ended_at >= ^redrive_from and
             r.ended_at <= ^now),
      order_by: [asc: r.started_at, asc: r.id]
    )
    |> Repo.all()
    |> Enum.each(&tick_safely(&1, now))
  end

  @doc """
  One tick of one run.

  An open run goes through spec 5.5 steps in order; the first match ends the
  tick. Step 1 writes `last_ticked_at` and, when the previous tick is more
  than 10 minutes old, restarts the stall clock (downtime is not a stall).
  The tick never pauses or resumes the run itself. When it ends a run, part
  1's finish effects try to stop the goal's work; if they cancel the run's
  own planning task, that task's pending and running wakes are cancelled
  with it (D49).

  `now` is the tick's observation time. `finish/3`, `pause/2` and the
  cleanup stamp their own wall-clock time, not `now`. Pass a run as it was
  loaded: step 1 skips the tick when one of the five observed values no
  longer matches the stored row.

  An ended run only gets the re-drive (spec 5.6), when its unacknowledged
  end is 0 to 15 minutes old at `now`, inclusive. Part 1's `stop_goal_tasks/1`
  rechecks under lock: still ended and unacknowledged, wall-clock age at most
  15 minutes, and no newer run of the same goal. It retries stopping goal work
  without cancelling its wakes; cancelling the run's own planning task also
  cancels that task's pending and running wakes. The re-drive does not send
  the end message, even if the finish effects never ran.
  """
  @spec tick(%GoalRun{}, DateTime.t()) :: :ok
  def tick(%GoalRun{status: :ended} = run, now) do
    age = DateTime.diff(now, run.ended_at, :second)

    if is_nil(run.acknowledged_at) and age >= 0 and age <= @redrive_window_seconds do
      stop_goal_tasks(run)
    end

    :ok
  end

  def tick(%GoalRun{status: status} = run, now) when status in [:running, :paused] do
    now = DateTime.truncate(now, :second)

    with {:ok, run} <- tick_touch(run, now) do
      goal = Repo.get!(Cympho.Goals.Goal, run.goal_id)
      company = Cympho.Companies.get_company!(run.company_id)

      cond do
        goal.status in ["completed", "cancelled"] ->
          tick_finish(run, :owner_stopped)

        ceo(run.company_id) == {:error, :not_found} ->
          tick_finish(run, :ceo_unrecoverable)

        not Cympho.Companies.active?(company) ->
          tick_company_inactive(run, company, now)

        DateTime.compare(now, run.stop_on) != :lt ->
          tick_finish(run, :deadline)

        true ->
          tick_limits(run, now)
      end
    end

    :ok
  end

  # Step 1. Writes only observed-row bookkeeping at tick entry (contract B.2,
  # D37: failures later in the tick can leave `last_ticked_at` fresh) and
  # returns the persisted row via RETURNING; a lost predicate skips this tick
  # (D9). No broadcast (contract C.5).
  defp tick_touch(%GoalRun{status: status} = run, now) when status in [:running, :paused] do
    previous = run.last_ticked_at || run.started_at

    changes =
      if DateTime.diff(now, previous, :second) > @tick_gap_seconds,
        do: [last_ticked_at: now, idle_since: now],
        else: [last_ticked_at: now]

    from(r in GoalRun, where: r.id == ^run.id and r.status in [:running, :paused], select: r)
    |> filter_expected(tick_expected(run), @expected_finish_fields)
    |> Repo.update_all(set: changes)
    |> case do
      {1, [persisted]} -> {:ok, persisted}
      {0, []} -> :skipped
    end
  end

  defp tick_expected(%GoalRun{} = run) do
    [
      status: run.status,
      paused_at: run.paused_at,
      idle_since: run.idle_since,
      last_ticked_at: run.last_ticked_at,
      zero_progress_cycles: run.zero_progress_cycles
    ]
  end

  # Step 3. All company-policy hard stops use this prefix, regardless of
  # period. By spec, a manual reason beginning with the same text is
  # classified identically. Any other pause holds the stall clock and only the
  # date is checked; the run goes on when the owner resumes the company.
  defp tick_company_inactive(run, company, now) do
    cond do
      String.starts_with?(company.paused_reason || "", @tick_budget_stop_prefix) ->
        tick_finish(run, :company_spend_limit)

      DateTime.compare(now, run.stop_on) != :lt ->
        tick_finish(run, :deadline)

      true ->
        _ = tick_put_idle_since(run, now)
        :ok
    end
  end

  # Steps 5 to 7. Same thresholds as part 3's gate (`>=`); the gate also
  # counts runs it has reserved and not started, the tick does not. A
  # paused run stops here.
  defp tick_limits(run, now) do
    usage = usage(run)

    cond do
      Decimal.gte?(usage.spent, run.spend_limit_usd) -> tick_finish(run, :spend_limit)
      usage.runs >= run.max_runs -> tick_finish(run, :run_limit)
      run.status == :paused -> :ok
      true -> tick_progress(run, usage, now)
    end
  end

  # Step 8, bounded recovery (part 5, which can skip or end the run itself).
  # On `:ok`, reload from the database before checking zero-progress cycles,
  # stall time, or the 80 % warning (contract C.5, D9).
  defp tick_progress(run, usage, now) do
    case Cympho.GoalRuns.auto_resume(run, now) do
      :skipped ->
        :ok

      {:ended, _reason} ->
        :ok

      :ok ->
        case Repo.get(GoalRun, run.id) do
          %GoalRun{status: :running} = fresh ->
            tick_after_resume(fresh, usage, now)

          _ ->
            :ok
        end
    end
  end

  # Step 9, two seeds in a row with nothing new.
  defp tick_after_resume(run, usage, now) do
    if run.zero_progress_cycles >= @tick_zero_progress_stop,
      do: tick_finish(run, :stalled, expected: tick_expected(run)),
      else: tick_stall_clock(run, usage, now)
  end

  # Step 10. 180 minutes with no completed agent run on a goal task. The
  # reason costs a look-up, so a task that finished meanwhile is looked for
  # once more, last, right before the ending; if there is one, this tick
  # does nothing and the next tick moves the clock.
  defp tick_stall_clock(run, usage, now) do
    case tick_idle_since(run, now) do
      {:ok, run, idle_since} ->
        if DateTime.diff(now, idle_since, :second) > @tick_stall_seconds do
          reason = tick_stall_reason()

          if tick_last_completion(run, idle_since),
            do: :ok,
            else: tick_finish(run, reason, expected: tick_expected(run))
        else
          tick_warn(run, usage, now)
        end

      :stale ->
        :ok
    end
  end

  # The clock moves to the newest completed agent run on a goal task since
  # it (contract A.1: status completed or succeeded, completed_at set). While
  # an agent's provider retry time lies ahead (part 5's
  # `provider_wait_until/2`) the clock is held at the tick's time. It is
  # never moved backwards, and an overdue wait does not hold it.
  defp tick_idle_since(run, now) do
    clock = run.idle_since || run.started_at

    clock =
      case tick_last_completion(run, clock) do
        %DateTime{} = completed_at -> completed_at
        nil -> clock
      end

    clock =
      case Cympho.GoalRuns.provider_wait_until(run, now) do
        %DateTime{} = until ->
          if DateTime.compare(until, now) == :gt and DateTime.compare(now, clock) == :gt,
            do: now,
            else: clock

        nil ->
          clock
      end

    if clock != run.idle_since do
      case tick_put_idle_since(run, clock) do
        {:ok, updated} -> {:ok, updated, updated.idle_since || clock}
        :stale -> :stale
      end
    else
      {:ok, run, clock}
    end
  end

  defp tick_last_completion(run, since) do
    from(r in Cympho.HeartbeatEngine.Run,
      join: i in Cympho.Issues.Issue,
      on: i.id == r.issue_id,
      where:
        r.company_id == ^run.company_id and i.company_id == ^run.company_id and
          i.goal_id == ^run.goal_id and
          r.status in ["completed", "succeeded"] and not is_nil(r.completed_at) and
          r.completed_at > ^since,
      select: max(r.completed_at)
    )
    |> Repo.one()
  end

  # A memory denial in the last 10 minutes names the stall `no_capacity`.
  defp tick_stall_reason do
    if memory_denied?(Cympho.RuntimeAdmission.snapshot()), do: :no_capacity, else: :stalled
  end

  # Step 11. At most once per run, when a tick sees the run at or above 80 %
  # of the spend or the run limit while it is running. Claims warned_at only
  # while status is :running and warned_at is nil. The page refresh goes
  # through part 1's `effect/3`, so a failed broadcast is logged and the
  # separate warning attempt still runs (contract B.2, C.5, D9).
  defp tick_warn(%GoalRun{status: :running, warned_at: nil} = run, usage, now) do
    if tick_near_limit?(run, usage) do
      {count, _} =
        from(r in GoalRun,
          where: r.id == ^run.id and r.status == ^:running and is_nil(r.warned_at)
        )
        |> Repo.update_all(set: [warned_at: now])

      if count == 1 do
        effect(run, :broadcast, fn ->
          Cympho.PubSubGuard.company_broadcast(
            run.company_id,
            "goal_runs",
            {:goal_run_changed, run.id}
          )
        end)

        alert_near_limit_if_running(run, usage)
      end
    end

    :ok
  end

  defp tick_warn(_run, _usage, _now), do: :ok

  defp tick_near_limit?(run, usage) do
    Decimal.gte?(
      Decimal.mult(usage.spent, 100),
      Decimal.mult(run.spend_limit_usd, @tick_warning_percent)
    ) or usage.runs * 100 >= run.max_runs * @tick_warning_percent
  end

  defp tick_put_idle_since(run, at) do
    from(r in GoalRun, where: r.id == ^run.id, select: r)
    |> filter_expected(tick_expected(run), @expected_finish_fields)
    |> Repo.update_all(set: [idle_since: at])
    |> case do
      {1, [updated]} -> {:ok, updated}
      {0, []} -> :stale
    end
  end

  # finish/3 is one statement, and part 1 logs the end. The six early
  # endings pass no `expected:`: they claim a paused run too, on purpose, and
  # can only answer {:error, :already_ended} (another ending won, or the row
  # is gone). Only the two stall endings pass `expected:` and can answer
  # {:error, :stale_state}. Either way nothing more happens.
  defp tick_finish(run, reason, opts \\ []) do
    case Cympho.GoalRuns.finish(run, reason, opts) do
      {:ok, _ended} -> :ok
      {:error, reason} when reason in [:already_ended, :stale_state] -> :ok
    end
  end

  defp tick_safely(run, now) do
    tick(run, now)
  rescue
    error ->
      Logger.error("GoalRuns: tick failed for a run, will retry next tick",
        component: "goal_runs",
        company_id: run.company_id,
        goal_run_id: run.id,
        error: Exception.format(:error, error, __STACKTRACE__)
      )
  catch
    kind, reason ->
      Logger.error("GoalRuns: tick aborted for a run, will retry next tick",
        component: "goal_runs",
        company_id: run.company_id,
        goal_run_id: run.id,
        kind: kind,
        error: inspect(reason)
      )
  end

  # Effect (4) of a winning finish: inside an Orchestrator completed turn scope, queue the run
  # id until after settlement; everywhere else, attempt the hand-over when the callback runs.
  # Exceptions and exits are logged and never block effect (5).
  #
  # Precondition: `finish/3` is called outside a transaction, or inside one that set the
  # deferral marker `:cympho_agent_actions_defer_terminal_effects` (part 2's action batch,
  # part 5's `resume_finish/3`). Inside a plain `Repo.transaction` part 1's `after_commit/1`
  # runs the effects at once, so the message would be handed over before the outer commit and
  # would stand if that transaction rolled back. No planned library code does this.
  defp alert_ended(%GoalRun{id: run_id}), do: alert_ended(run_id)

  defp alert_ended(run_id) when is_binary(run_id) do
    case Process.get(@end_alerts_key) do
      queued when is_list(queued) ->
        Process.put(@end_alerts_key, [run_id | queued])
        :ok

      _ ->
        alert_deliver_ended(run_id)
    end
  end

  defp alert_deliver_ended(run_id) do
    run = Repo.get!(GoalRun, run_id)
    alert_deliver_ended_run(run)
  rescue
    error ->
      Logger.warning("GoalRuns: could not send the run-ended alert",
        component: "goal_runs",
        goal_run_id: run_id,
        error: Exception.message(error)
      )

      :ok
  catch
    :exit, reason ->
      Logger.warning("GoalRuns: run-ended alert exited",
        component: "goal_runs",
        goal_run_id: run_id,
        error: inspect(reason)
      )

      :ok
  end

  defp alert_deliver_ended_run(%GoalRun{} = run) do
    open = task_counts(run.goal_id).open
    label = GoalRun.reason_label(run.stop_reason, open)
    url = CymphoWeb.Endpoint.url() <> "/goals/#{run.goal_id}/run"

    body =
      Enum.join(
        [
          alert_title_line(run),
          label <> ".",
          alert_usage_line(run, usage(run)),
          alert_open_line(open),
          "Open the report: #{url}"
        ],
        "\n"
      )

    alert_send(run, "Hands-off run ended: " <> label, body)
  rescue
    error ->
      Logger.warning("GoalRuns: could not send the run-ended alert",
        component: "goal_runs",
        company_id: run.company_id,
        goal_run_id: run.id,
        error: Exception.message(error)
      )

      :ok
  catch
    :exit, reason ->
      Logger.warning("GoalRuns: run-ended alert exited",
        component: "goal_runs",
        company_id: run.company_id,
        goal_run_id: run.id,
        error: inspect(reason)
      )

      :ok
  end

  # The text is built first, from the figures the tick decided on. The run
  # row is then locked FOR UPDATE only for the hand-over, so a run the
  # locked check finds ended or paused gets no warning (D9).
  defp alert_near_limit_if_running(%GoalRun{id: run_id, company_id: company_id} = run, usage) do
    {subject, body} = alert_near_limit_message(run, usage)

    Repo.transaction(fn ->
      case from(r in GoalRun, where: r.id == ^run_id, lock: "FOR UPDATE") |> Repo.one() do
        %GoalRun{status: :running} = fresh -> alert_send(fresh, subject, body)
        _ -> :ok
      end
    end)

    :ok
  rescue
    error ->
      Logger.warning("GoalRuns: could not send the 80 percent warning",
        component: "goal_runs",
        company_id: company_id,
        goal_run_id: run_id,
        error: Exception.message(error)
      )

      :ok
  catch
    :exit, reason ->
      Logger.warning("GoalRuns: 80 percent warning exited",
        component: "goal_runs",
        company_id: company_id,
        goal_run_id: run_id,
        error: inspect(reason)
      )

      :ok
  end

  defp alert_near_limit_message(%GoalRun{} = run, usage) do
    url = CymphoWeb.Endpoint.url() <> "/goals/#{run.goal_id}/run"

    body =
      Enum.join(
        [
          alert_title_line(run),
          alert_usage_line(run, usage),
          "It stops at the first of: goal met, " <>
            "#{CymphoWeb.Format.money(run.spend_limit_usd)} spent, " <>
            "#{run.max_runs} runs, #{Calendar.strftime(run.stop_on, "%a %-d %b")}.",
          "Open the control room: #{url}"
        ],
        "\n"
      )

    {"A hands-off run is near a limit", body}
  end

  # Members of the run's company with an enabled channel that allows the
  # event (the default is on, `Users.default_event_config/0`). Filtering here
  # spawns no task when nobody would get it; the Dispatcher checks again.
  # Each member is checked and handed over on its own: a preference that
  # cannot be read, or a hand-over that fails, is logged and the next member
  # is tried.
  defp alert_send(%GoalRun{} = run, subject, body) do
    metadata = %{type: "goal_run_ended", goal_run_id: run.id, goal_id: run.goal_id}

    from(p in Cympho.Notifications.NotificationPreference,
      join: m in Cympho.Companies.CompanyMembership,
      on: m.user_id == p.user_id,
      where: m.company_id == ^run.company_id and p.enabled == true
    )
    |> Repo.all()
    |> Enum.filter(&alert_allowed?(run, &1))
    |> Enum.map(& &1.user_id)
    |> Enum.uniq()
    |> Enum.each(&alert_enqueue(run, subject, body, &1, metadata))
  end

  defp alert_allowed?(%GoalRun{} = run, pref) do
    Cympho.Notifications.Dispatcher.event_allowed?(pref, "goal_run_ended")
  rescue
    error ->
      Logger.warning("GoalRuns: skipped an unreadable alert preference",
        component: "goal_runs",
        company_id: run.company_id,
        goal_run_id: run.id,
        user_id: pref.user_id,
        error: Exception.message(error)
      )

      false
  end

  defp alert_enqueue(%GoalRun{} = run, subject, body, user_id, metadata) do
    case Cympho.Notifications.notify_async(subject, body, user_id, metadata) do
      {:ok, _pid} -> :ok
      other -> alert_enqueue_failed(run, user_id, inspect(other))
    end
  rescue
    error -> alert_enqueue_failed(run, user_id, Exception.message(error))
  catch
    :exit, reason -> alert_enqueue_failed(run, user_id, inspect(reason))
  end

  defp alert_enqueue_failed(%GoalRun{} = run, user_id, error) do
    Logger.warning("GoalRuns: could not enqueue a run alert",
      component: "goal_runs",
      company_id: run.company_id,
      goal_run_id: run.id,
      user_id: user_id,
      error: error
    )

    :ok
  end

  # First line of both messages: which company, which goal. The goal is read
  # inside the run's own company (`Goals.get_company_goal/2`); a run row that
  # points at another company's goal does not match here, the caller's rescue
  # logs it and no message is sent.
  defp alert_title_line(%GoalRun{} = run) do
    {:ok, goal} = Cympho.Goals.get_company_goal(run.company_id, run.goal_id)
    company = Cympho.Companies.get_company!(run.company_id)
    "#{company.name}: #{goal.title}"
  end

  defp alert_usage_line(%GoalRun{} = run, usage) do
    "Recorded spend #{CymphoWeb.Format.money(usage.spent)} of " <>
      "#{CymphoWeb.Format.money(run.spend_limit_usd)} " <>
      "and used #{usage.runs} of #{run.max_runs} runs."
  end

  defp alert_open_line(0), do: "No task under this goal is left open."
  defp alert_open_line(1), do: "1 task under this goal is left open."
  defp alert_open_line(count), do: "#{count} tasks under this goal are left open."
end
