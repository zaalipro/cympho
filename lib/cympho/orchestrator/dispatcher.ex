defmodule Cympho.Orchestrator.Dispatcher do
  @moduledoc """
  Polls the DB for runnable issues and dispatches agent sessions.

  Configuration (app env):
    - :poll_interval          — ms between polls (default 30_000)
    - :max_concurrent_agents — max simultaneous dispatches (default: scales
      with `:erlang.system_info(:schedulers_online)`, see `max_concurrent/0`)
    - :active_states         — issue states considered runnable (default [:todo, :in_review])
    - :terminal_states       — issue states that stop reconciliation (default [:done, :cancelled])
    - :only_issue_id          — optional issue UUID for focused dispatch

  The dispatcher finds assigned or unassigned issues in active states, checks
  each one out for a company-scoped eligible agent, then starts an Orchestrator
  session.
  """

  # `shutdown: 10_000` gives terminate/2 enough time to release in-flight
  # issues back to :todo before the supervisor brutally kills the process.
  # Default 5s was too tight under load.
  use GenServer, restart: :permanent, shutdown: 10_000
  require Logger
  import Ecto.Query
  alias Cympho.Orchestrator.Dispatcher.State
  alias Cympho.Orchestrator.Dispatcher.Router
  alias Cympho.Orchestrator
  alias Cympho.Issues
  alias Cympho.Agents
  alias Cympho.Companies
  alias Cympho.HeartbeatEngine
  alias Cympho.Runtime
  alias Cympho.RuntimeAdmission
  alias Cympho.Adapters
  alias Cympho.Adapters.Adapter
  alias Cympho.HeartbeatEngine.WakeupQueue
  alias Cympho.Companies.Company
  alias Cympho.Agents.Agent
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues.Issue
  alias Cympho.Wakes.AgentWake
  alias Cympho.Workspaces
  alias Cympho.Finances.TokenUsage
  alias Cympho.GoalRuns
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.Repo

  @poll_interval Application.compile_env(:cympho, [:orchestrator, :poll_interval], 30_000)
  @active_states Application.compile_env(:cympho, [:orchestrator, :active_states], [
                   :todo,
                   :in_review
                 ])
  @terminal_states Application.compile_env(:cympho, [:orchestrator, :terminal_states], [
                     :done,
                     :cancelled
                   ])
  @max_retries Application.compile_env(:cympho, [:orchestrator, :max_retries], 5)
  @base_backoff_ms Application.compile_env(:cympho, [:orchestrator, :base_backoff_ms], 30_000)
  @max_backoff_ms Application.compile_env(:cympho, [:orchestrator, :max_backoff_ms], 600_000)
  @adapter_stop_confirm_attempts 10
  @adapter_stop_confirm_sleep_ms 25
  @adapter_ledger_retry_ms 250
  @default_company_stop_deadline_ms 12_000
  @default_company_stop_max_concurrency 8
  @dispatcher_snapshot_timeout_ms 1_000
  @orphan_checkout_grace_seconds 15 * 60
  @low_power_priorities [:critical, :high]
  @poll_demand_table :cympho_dispatcher_poll_demands
  @poll_demand_retries 5
  # Delivery roles the CTO both manages and outranks, so it can staff them
  # itself. See `staffing_owner/2`.
  @cto_staffed_roles Cympho.Agents.Agent.pr_delivery_roles()

  # Client

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Returns the current set of running issue ids."
  def running_issue_ids do
    GenServer.call(__MODULE__, :running_issue_ids)
  end

  @doc "Returns the dispatcher's current state snapshot for debugging."
  def state do
    GenServer.call(__MODULE__, :state)
  end

  @doc "Requests an immediate poll when the dispatcher is running."
  def poll_now do
    send_demand_poll(:global, :demand_poll, @poll_demand_retries)
  end

  @doc "Returns whether autonomous dispatch is enabled for this runtime."
  def enabled? do
    :cympho
    |> Application.get_env(:orchestrator, [])
    |> Keyword.get(:enabled, true)
  end

  @doc """
  Returns whether an issue may be selected by the automatic dispatcher poll.

  Blocked issues are intentionally parked unless a subordinate explicitly
  escalated the issue to a manager. Operators can relaunch ordinary blocked
  issues through the issue page, which reopens the issue to `:todo`, and
  blocker-resolution flows also reopen dependents explicitly. Keeping this rule
  here prevents a broad `:active_states` override from making blocked work
  runnable again.
  """
  def runnable_candidate?(%Issue{status: status} = issue) when status in [:blocked, "blocked"] do
    not Issues.issue_runtime_paused?(issue) and
      not Issues.is_blocked?(issue) and
      runtime_mode_allows_issue?(issue) and
      pending_blocked_resume_wake?(issue.id)
  end

  def runnable_candidate?(%Issue{} = issue) do
    not Issues.issue_runtime_paused?(issue) and
      not Issues.is_blocked?(issue) and
      runtime_mode_allows_issue?(issue)
  end

  @doc "Requests an immediate poll scoped to one company."
  def poll_company(company_id) when is_binary(company_id) do
    send_demand_poll({:company, company_id}, {:poll_company, company_id}, @poll_demand_retries)
  end

  @doc """
  Stops active orchestrator sessions for a company and releases in-progress
  issues so operators can regain control immediately.
  """
  def stop_company(company_id, reason \\ :operator_stop)

  def stop_company(company_id, reason) when is_binary(company_id) do
    case Process.whereis(__MODULE__) do
      nil ->
        {:ok, stop_company_runtime(company_id, reason, MapSet.new())}

      pid ->
        running_issue_ids = dispatcher_running_issue_ids(pid)
        result = stop_company_runtime(company_id, reason, running_issue_ids, self())
        send(pid, {:company_stop_finished, result.issue_ids -- result.deferred_issue_ids})
        {:ok, result}
    end
  end

  def stop_company(_company_id, _reason), do: {:error, :invalid_company_id}

  @doc """
  Stops active orchestrator/runtime work for one issue and releases its checkout.
  """
  def stop_issue(issue_id, reason \\ :operator_issue_pause)

  def stop_issue(issue_id, reason) when is_binary(issue_id) do
    result =
      issue_id
      |> issue_runtime_issues()
      |> Enum.reduce(empty_stop_result(reason), &stop_runtime_issue/2)
      |> Map.update!(:issue_ids, &Enum.reverse/1)

    {:ok, result}
  end

  def stop_issue(_issue_id, _reason), do: {:error, :invalid_issue_id}

  @doc """
  Enqueues a wake for an issue's current assignee, or polls for assignment when
  the issue is unassigned.
  """
  def enqueue_wake(issue_id, reason, metadata \\ %{}) when is_binary(issue_id) do
    with {:ok, issue} <- Issues.get_issue(issue_id) do
      cond do
        Issues.issue_runtime_paused?(issue) ->
          {:error, :issue_runtime_paused}

        company_paused?(issue.company_id) ->
          {:error, :company_paused}

        issue.assignee_id ->
          result =
            WakeupQueue.enqueue(%{
              agent_id: issue.assignee_id,
              issue_id: issue.id,
              reason: to_string(reason),
              triggered_by_type: "system",
              metadata: metadata
            })

          dispatch = fn ->
            _ = Cympho.AgentHeartbeat.trigger_heartbeat(issue.assignee_id)
            _ = poll_now()
            :ok
          end

          if Process.get(:cympho_agent_actions_defer_terminal_effects, false),
            do: Cympho.HeartbeatEngine.defer_post_commit(dispatch),
            else: dispatch.()

          result

        true ->
          if Process.get(:cympho_agent_actions_defer_terminal_effects, false),
            do: Cympho.HeartbeatEngine.defer_post_commit(fn -> poll_now() end),
            else: poll_now()

          {:ok, :queued_for_dispatch}
      end
    end
  end

  defp company_paused?(nil), do: false

  defp company_paused?(company_id) do
    case Cympho.Repo.get(Company, company_id) do
      %Company{} = company -> not Companies.active?(company)
      nil -> false
    end
  end

  # Server

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    :ets.new(@poll_demand_table, [:named_table, :public, :set, write_concurrency: true])

    # Always recover orphans once on boot — even when the orchestrator is
    # disabled — so live-node strands and non-dispatcher checkouts do not
    # wait for a manual Ops pass or a full restart. Polling only runs when
    # dispatch is enabled.
    state = if enabled?(), do: schedule_poll(State.new(opts)), else: State.new(opts)

    # Hand recovery off to handle_continue so init/1 returns fast even if
    # the recovery scan hits a slow DB. Without this, a stuck Repo blocks
    # the whole supervisor boot.
    #
    # In test env there is no Ecto sandbox connection for this process, so the
    # scan would fail on every boot and log an ownership error that buries real
    # failures. Recovery tests call handle_continue/2 and the recover_* helpers
    # directly, which is the same code path.
    # Orchestrators are deliberately unlinked and survive a Dispatcher crash.
    # Rebuild their slot accounting in a continue before the first mailbox
    # message can dispatch more work. This must run even when orphan recovery
    # is disabled (notably in tests), because it is normal restart state rather
    # than repair work.
    {:ok, state, {:continue, :rebuild_live_sessions}}
  end

  defp recover_on_boot?, do: Application.get_env(:cympho, :dispatcher_recover_on_boot?, true)

  @impl true
  def handle_continue(:rebuild_live_sessions, %State{} = state) do
    state = rebuild_live_sessions(state)

    if recover_on_boot?() do
      recover_orphans()
    end

    {:noreply, state}
  end

  # Backward-compatible direct entry used by recovery tests and operators.
  def handle_continue(:recover_orphans, %State{} = state) do
    state = rebuild_live_sessions(state)
    recover_orphans()
    {:noreply, state}
  end

  defp recover_orphans do
    _ = Cympho.Recovery.process_due(limit: 50)
    recover_orphaned_runs()
    _ = recover_orphaned_in_progress()
    _ = recover_stale_checkouts()
    :ok
  end

  @doc false
  @spec rebuild_live_sessions(State.t()) :: State.t()
  def rebuild_live_sessions(%State{} = state) do
    # This is normally called once with a fresh State after Dispatcher restart.
    # Clearing any supplied monitors makes the helper idempotent in tests and
    # prevents a second rebuild from accumulating duplicate DOWN messages.
    Enum.each(Map.keys(state.monitors), &Process.demonitor(&1, [:flush]))

    entries = live_registry_entries()
    valid_issue_ids = valid_live_session_issue_ids(entries)

    {running_issue_ids, monitors} =
      Enum.reduce(entries, {MapSet.new(), %{}}, fn {issue_id, pid}, {running, monitors} ->
        if MapSet.member?(valid_issue_ids, issue_id) do
          ref = Process.monitor(pid)
          {MapSet.put(running, issue_id), Map.put(monitors, ref, issue_id)}
        else
          {running, monitors}
        end
      end)

    live_controller_pids = entries |> Enum.map(&elem(&1, 1)) |> MapSet.new()

    adapter_sessions =
      case Cympho.AdapterSessions.active_sessions() do
        {:ok, sessions} -> sessions
        {:error, :not_started} -> raise "adapter session ledger unavailable"
      end

    {running_issue_ids, monitors} =
      adapter_sessions
      |> Enum.reduce({running_issue_ids, monitors}, fn session, {running, monitors} ->
        if orphan_cleanup_session?(session, live_controller_pids) do
          ref = Process.monitor(session.pid)

          {
            MapSet.put(running, session.issue_id),
            Map.put(
              monitors,
              ref,
              {:adapter_cleanup, session.issue_id, :dispatcher_restart, :crash}
            )
          }
        else
          {running, monitors}
        end
      end)

    if MapSet.size(running_issue_ids) > 0 do
      Logger.info(
        "[Dispatcher] restored #{MapSet.size(running_issue_ids)} live orchestrator slot(s) after restart"
      )
    end

    %{state | running_issue_ids: running_issue_ids, monitors: monitors}
  end

  defp orphan_cleanup_session?(
         %{pid: pid, controller_pid: controller_pid, issue_id: issue_id},
         live_controller_pids
       )
       when is_pid(pid) and is_binary(issue_id) do
    Process.alive?(pid) and
      not MapSet.member?(live_controller_pids, controller_pid) and
      (not is_pid(controller_pid) or not Process.alive?(controller_pid))
  end

  defp orphan_cleanup_session?(_session, _live_controller_pids), do: false

  defp live_registry_entries do
    Cympho.OrchestratorRegistry
    |> Registry.select([
      {{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2"}}]}
    ])
    |> Enum.filter(fn
      {issue_id, pid} when is_binary(issue_id) and is_pid(pid) -> Process.alive?(pid)
      _ -> false
    end)
    |> Enum.uniq_by(fn {issue_id, _pid} -> issue_id end)
  rescue
    error ->
      Logger.error("[Dispatcher] failed to enumerate live orchestrators: #{inspect(error)}")
      []
  end

  defp valid_live_session_issue_ids([]), do: MapSet.new()

  defp valid_live_session_issue_ids(entries) do
    issue_ids = Enum.map(entries, &elem(&1, 0))

    # Registry cleanup is asynchronous relative to process death. Requiring an
    # authoritative in-progress issue prevents a stale key (or a process that
    # registered but failed before checkout) from pinning capacity forever.
    from(i in Issue,
      left_join: r in Run,
      on: r.id == i.checkout_run_id,
      where:
        i.id in ^issue_ids and i.status == :in_progress and
          (is_nil(i.checkout_run_id) or
             (r.status in ["pending", "queued", "running"] and r.issue_id == i.id and
                r.agent_id == i.assignee_id)),
      select: i.id
    )
    |> Cympho.Repo.all()
    |> MapSet.new()
  rescue
    error ->
      # DB-backed dispatch cannot safely proceed during the same outage. Keep
      # live registry entries counted conservatively rather than reopening all
      # slots and oversubscribing the host as connectivity returns.
      Logger.error(
        "[Dispatcher] failed to validate live orchestrators; retaining their slots: #{inspect(error)}"
      )

      entries |> Enum.map(&elem(&1, 0)) |> MapSet.new()
  end

  defp recover_orphaned_runs do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    {:ok, cutoff} = Cympho.HeartbeatEngine.recovery_cutoff(now: now)

    Cympho.HeartbeatEngine.find_orphaned_runs_before(cutoff)
    |> Enum.each(fn run ->
      unless live_orchestrator?(run.issue_id) do
        case Cympho.Recovery.recover_orphaned_run(run, now: now, stale_cutoff: cutoff) do
          {:ok, %{run: recovered, outcome: outcome}} ->
            level = if outcome == :recovered, do: :warning, else: :info

            Logger.log(
              level,
              "[Dispatcher] orphaned run #{run.id} (issue=#{run.issue_id}, status=#{run.status}) → #{recovered.status} (#{outcome})"
            )

          {:error, reason} ->
            Logger.error(
              "[Dispatcher] failed to recover orphaned run #{run.id}: #{inspect(reason)}"
            )
        end
      end
    end)
  rescue
    error ->
      Logger.error("[Dispatcher] orphan run recovery failed: #{inspect(error)}")
      :ok
  end

  @doc """
  Reclaims stranded `:in_progress` issues that have no live Orchestrator and
  no non-terminal run.

  Uses `Issues.clear_checkout_lock/2` so the intended assignee is preserved
  for the next dispatch. Safe to call from boot, dispatcher poll, and the
  heartbeat watchdog tick.

  Returns `%{checked: n, recovered: n, skipped: n, exhausted: n}`.
  """
  @spec recover_orphaned_in_progress() :: %{
          checked: non_neg_integer(),
          recovered: non_neg_integer(),
          skipped: non_neg_integer(),
          exhausted: non_neg_integer()
        }
  def recover_orphaned_in_progress do
    {result, _telemetry} = recover_orphaned_in_progress_with_telemetry()
    result
  end

  @doc false
  @spec recover_orphaned_in_progress_with_telemetry() ::
          {%{
             checked: non_neg_integer(),
             recovered: non_neg_integer(),
             skipped: non_neg_integer(),
             exhausted: non_neg_integer()
           }, %{cases_created: non_neg_integer(), attempts: non_neg_integer()}}
  def recover_orphaned_in_progress_with_telemetry do
    stale_before =
      DateTime.utc_now()
      |> DateTime.add(-@orphan_checkout_grace_seconds, :second)

    in_progress =
      from(i in Issue,
        where:
          i.status == :in_progress and
            fragment("COALESCE(?, ?) < ?", i.checked_out_at, i.updated_at, ^stale_before),
        select: %{id: i.id, assignee_id: i.assignee_id}
      )
      |> Cympho.Repo.all()

    issue_ids = Enum.map(in_progress, & &1.id)
    active_run_issue_ids = issue_ids_with_active_runs(issue_ids)
    existing_sources = recovery_source_keys("issue_checkout")

    {result, telemetry, _seen_sources} =
      Enum.reduce(
        in_progress,
        {%{checked: 0, recovered: 0, skipped: 0, exhausted: 0}, %{cases_created: 0, attempts: 0},
         existing_sources},
        fn %{id: issue_id, assignee_id: assignee_id}, {acc, telemetry, seen_sources} ->
          acc = %{acc | checked: acc.checked + 1}

          cond do
            live_orchestrator?(issue_id) ->
              {Map.update!(acc, :skipped, &(&1 + 1)), telemetry, seen_sources}

            MapSet.member?(active_run_issue_ids, issue_id) ->
              {Map.update!(acc, :skipped, &(&1 + 1)), telemetry, seen_sources}

            true ->
              {status, recovery_case} = reclaim_orphaned_issue_with_case(issue_id, assignee_id)
              acc = update_orphan_result(acc, status)

              {telemetry, seen_sources} =
                update_recovery_telemetry(telemetry, seen_sources, recovery_case)

              {acc, telemetry, seen_sources}
          end
        end
      )

    {result, telemetry}
  rescue
    # Recovery is best-effort; never let a transient DB issue block boot/poll.
    error ->
      Logger.error("[Dispatcher] orphan recovery failed: #{inspect(error)}")
      {%{checked: 0, recovered: 0, skipped: 0, exhausted: 0}, %{cases_created: 0, attempts: 0}}
  end

  defp update_orphan_result(acc, :recovered), do: %{acc | recovered: acc.recovered + 1}
  defp update_orphan_result(acc, :exhausted), do: %{acc | exhausted: acc.exhausted + 1}
  defp update_orphan_result(acc, _), do: %{acc | skipped: acc.skipped + 1}

  defp reclaim_orphaned_issue_with_case(issue_id, assignee_id) do
    case Issues.get_issue(issue_id) do
      {:ok, %Issue{} = issue} ->
        case Cympho.Recovery.recover_orphaned_issue(issue) do
          {:ok, %{outcome: :recovered, case: recovery_case}} ->
            Logger.warning(
              "[Dispatcher] recovered orphaned issue #{issue_id} (assignee=#{assignee_id || "none"}) → :todo"
            )

            {:recovered, recovery_case}

          {:ok, %{outcome: :exhausted, case: recovery_case}} ->
            {:exhausted, recovery_case}

          {:ok, %{outcome: _outcome, case: recovery_case}} ->
            {:skipped, recovery_case}

          {:error, reason} ->
            Logger.error(
              "[Dispatcher] failed to release orphaned issue #{issue_id}: #{inspect(reason)}"
            )

            {:skipped, nil}
        end

      _ ->
        {:skipped, nil}
    end
  end

  defp recovery_source_keys(source_type) do
    from(c in Cympho.Recovery.RecoveryCase,
      where:
        c.source_type == ^source_type and c.state in ^Cympho.Recovery.RecoveryCase.active_states(),
      select: {c.source_type, c.source_id}
    )
    |> Cympho.Repo.all()
    |> MapSet.new()
  end

  defp update_recovery_telemetry(telemetry, seen_sources, nil), do: {telemetry, seen_sources}

  defp update_recovery_telemetry(telemetry, seen_sources, %{source_type: type, source_id: id}) do
    source = {type, id}
    attempts = telemetry.attempts + 1

    if MapSet.member?(seen_sources, source) do
      {%{telemetry | attempts: attempts}, seen_sources}
    else
      {%{telemetry | attempts: attempts, cases_created: telemetry.cases_created + 1},
       MapSet.put(seen_sources, source)}
    end
  end

  defp live_orchestrator?(issue_id) do
    case Orchestrator.whereis(issue_id) do
      nil -> live_adapter_worker?(issue_id)
      pid -> Process.alive?(pid) or live_adapter_worker?(issue_id)
    end
  end

  defp live_adapter_worker?(issue_id) do
    case Cympho.AdapterSessions.owners_for_issue(issue_id) do
      {:ok, []} -> false
      {:ok, [_ | _]} -> true
      {:error, :not_started} -> true
    end
  end

  defp issue_ids_with_active_runs([]), do: MapSet.new()

  defp issue_ids_with_active_runs(issue_ids) do
    from(r in Run,
      where: r.issue_id in ^issue_ids and r.status in ["pending", "queued", "running"],
      select: r.issue_id,
      distinct: true
    )
    |> Cympho.Repo.all()
    |> MapSet.new()
  end

  @doc """
  Sweeps stale checked-out issues (age threshold) back to `:todo` while
  preserving assignee. Reuses `RuntimeOperations` company-agnostic recovery.
  """
  @spec recover_stale_checkouts() :: %{
          checked: non_neg_integer(),
          released: non_neg_integer(),
          failed: non_neg_integer(),
          exhausted: non_neg_integer()
        }
  def recover_stale_checkouts do
    {result, _telemetry} = recover_stale_checkouts_with_telemetry()
    result
  end

  @doc false
  def recover_stale_checkouts_with_telemetry do
    Cympho.Recovery.recover_stale_checkouts_with_telemetry()
  rescue
    error ->
      Logger.error("[Dispatcher] stale checkout recovery failed: #{inspect(error)}")
      {%{checked: 0, released: 0, failed: 0, exhausted: 0}, %{cases_created: 0, attempts: 0}}
  end

  @impl true
  def handle_call(:running_issue_ids, _from, %State{} = state) do
    {:reply, MapSet.to_list(state.running_issue_ids), state}
  end

  @impl true
  def handle_call(:state, _from, %State{} = state) do
    {:reply, state, state}
  end

  @impl true
  def handle_call({:stop_company, company_id, reason}, {requester, _tag} = from, %State{} = state) do
    # Backward-compatible message handling for callers that bypass stop_company/2.
    # Cleanup must never execute inside this single global GenServer.
    dispatcher = self()

    {:ok, _pid} =
      Task.start(fn ->
        result = stop_company_runtime(company_id, reason, state.running_issue_ids, requester)
        GenServer.reply(from, {:ok, result})
        send(dispatcher, {:company_stop_finished, result.issue_ids -- result.deferred_issue_ids})
      end)

    {:noreply, state}
  end

  @impl true
  def handle_info(:poll, %State{} = state) do
    if enabled?() do
      # Backward-compatible direct :poll handling. Normal demand and periodic
      # polls use separate messages so demand cannot reset periodic cadence.
      state = state |> do_poll() |> schedule_poll()
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info(:demand_poll, %State{} = state) do
    clear_poll_demand(:global)

    if enabled?(),
      do: {:noreply, state |> do_poll() |> ensure_periodic_poll()},
      else: {:noreply, state}
  end

  def handle_info({:periodic_poll, token}, %State{poll_token: token} = state)
      when is_reference(token) do
    if enabled?() do
      {:noreply, state |> do_poll() |> schedule_poll()}
    else
      {:noreply, %{state | poll_timer: nil, poll_token: nil}}
    end
  end

  def handle_info({:periodic_poll, _stale_token}, %State{} = state),
    do: {:noreply, state}

  @impl true
  def handle_info({:poll_company, company_id}, %State{} = state) do
    clear_poll_demand({:company, company_id})

    if enabled?() do
      state = state |> do_poll(company_id) |> ensure_periodic_poll()
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:session_ended, issue_id, _reason}, %State{} = state) do
    {:noreply, reconcile_issue_tracking(state, issue_id)}
  end

  def handle_info(
        {:timeout, ref, :retry_issue_tracking},
        %State{tracking_retry: {ref, ids}} = state
      ) do
    {:noreply, Enum.reduce(ids, %{state | tracking_retry: nil}, &recheck_existing/2)}
  end

  def handle_info({:timeout, _stale_ref, :retry_issue_tracking}, %State{} = state),
    do: {:noreply, state}

  def handle_info({:company_stop_finished, issue_ids}, %State{} = state)
      when is_list(issue_ids) do
    {:noreply, Enum.reduce(issue_ids, state, &recheck_existing/2)}
  end

  def handle_info({:defer_adapter_cleanup, issue_id, worker_pid, reason}, %State{} = state)
      when is_binary(issue_id) and is_pid(worker_pid) do
    {:noreply, monitor_adapter_workers(state, issue_id, [worker_pid], reason, :stop)}
  end

  def handle_info({:retry_issue_cleanup, issue_id, reason}, %State{} = state) do
    case Cympho.AdapterSessions.cancel_for_issue(issue_id, reason) do
      {:ok, []} ->
        case safe_stop_issue_for_retry(issue_id, reason) do
          {:ok, %{deferred_issue_ids: deferred}} ->
            running_issue_ids =
              if issue_id in deferred,
                do: MapSet.put(state.running_issue_ids, issue_id),
                else: MapSet.delete(state.running_issue_ids, issue_id)

            running_classes =
              if issue_id in deferred,
                do: state.running_classes,
                else: Map.delete(state.running_classes, issue_id)

            {:noreply,
             %{state | running_issue_ids: running_issue_ids, running_classes: running_classes}}

          {:error, :retry} ->
            Process.send_after(
              self(),
              {:retry_issue_cleanup, issue_id, reason},
              @adapter_ledger_retry_ms
            )

            {:noreply,
             %{state | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id)}}

          _completed ->
            {:noreply,
             %{state | running_issue_ids: MapSet.delete(state.running_issue_ids, issue_id)}}
        end

      {:ok, workers} ->
        {:noreply, monitor_adapter_workers(state, issue_id, workers, reason, :stop)}

      {:error, :not_started} ->
        Process.send_after(
          self(),
          {:retry_issue_cleanup, issue_id, reason},
          @adapter_ledger_retry_ms
        )

        {:noreply, %{state | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id)}}
    end
  end

  def handle_info(
        {:retry_controller_cleanup, issue_id, controller_pid, reason},
        %State{} = state
      ) do
    case Cympho.AdapterSessions.owners_for_controller(controller_pid) do
      {:ok, []} ->
        unless graceful_down_reason?(reason) or live_orchestrator?(issue_id) do
          release_crashed_session_issue(issue_id, reason)
        end

        {:noreply, reconcile_issue_tracking(state, issue_id)}

      {:ok, workers} ->
        action = if(graceful_down_reason?(reason), do: :stop, else: :crash)
        {:noreply, monitor_adapter_workers(state, issue_id, workers, reason, action)}

      {:error, :not_started} ->
        Process.send_after(
          self(),
          {:retry_controller_cleanup, issue_id, controller_pid, reason},
          @adapter_ledger_retry_ms
        )

        {:noreply, %{state | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id)}}
    end
  end

  # Orchestrator process went down. Normal terminations already sent
  # :session_ended from terminate/2; this covers brutal kills (exit signals
  # that skip terminate) so the concurrency slot is freed and a stranded
  # :in_progress issue is released for re-dispatch instead of waiting for
  # the next watchdog sweep.
  @impl true
  def handle_info({:DOWN, ref, :process, pid, reason}, %State{} = state) do
    case Map.pop(state.monitors, ref) do
      {nil, monitors} ->
        {:noreply, %{state | monitors: monitors}}

      {{:adapter_cleanup, issue_id, orchestrator_reason, action}, monitors} ->
        if adapter_cleanup_pending?(monitors, issue_id) do
          {:noreply, %{state | monitors: monitors}}
        else
          finish_adapter_cleanup(state, monitors, issue_id, orchestrator_reason, action)
        end

      {issue_id, monitors} ->
        state = %{state | monitors: monitors}

        case Cympho.AdapterSessions.owners_for_controller(pid) do
          {:ok, [_ | _] = workers} ->
            action = if(graceful_down_reason?(reason), do: :stop, else: :crash)
            {:noreply, monitor_adapter_workers(state, issue_id, workers, reason, action)}

          {:ok, []} ->
            unless graceful_down_reason?(reason) or live_orchestrator?(issue_id) do
              release_crashed_session_issue(issue_id, reason)
            end

            {:noreply, reconcile_issue_tracking(state, issue_id)}

          {:error, :not_started} ->
            Process.send_after(
              self(),
              {:retry_controller_cleanup, issue_id, pid, reason},
              @adapter_ledger_retry_ms
            )

            {:noreply,
             %{state | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id)}}
        end
    end
  end

  @impl true
  def handle_info({:EXIT, _from, _reason}, %State{} = state) do
    {:noreply, state}
  end

  # Orchestrators are deliberately unlinked and may register a worker at any
  # point while this process terminates. There is no atomic snapshot spanning
  # the Orchestrator registry, adapter ledger, and database, so releasing here
  # has an unavoidable check/use race. Fail closed and let the replacement
  # Dispatcher's authoritative boot reconciliation release only proven orphans.
  @impl true
  def terminate(reason, %State{running_issue_ids: running}) do
    Logger.info(
      "[Dispatcher] terminating (reason=#{inspect(reason)}); preserving #{MapSet.size(running)} in-flight issue fence(s) for restart reconciliation"
    )

    :ok
  end

  # Internal

  # Keeps exactly one pending periodic poll. A token makes any timer message
  # already in the mailbox harmless after a replacement.
  defp schedule_poll(%State{} = state) do
    if is_reference(state.poll_timer), do: Process.cancel_timer(state.poll_timer)
    token = make_ref()

    %{
      state
      | poll_timer: Process.send_after(self(), {:periodic_poll, token}, @poll_interval),
        poll_token: token
    }
  end

  defp ensure_periodic_poll(%State{poll_timer: nil} = state), do: schedule_poll(state)
  defp ensure_periodic_poll(%State{} = state), do: state

  defp send_demand_poll(_key, _message, 0), do: {:error, :not_started}

  defp send_demand_poll(key, message, retries) do
    try do
      pid = Process.whereis(__MODULE__)

      cond do
        is_nil(pid) ->
          {:error, :not_started}

        :ets.info(@poll_demand_table, :owner) != pid ->
          retry_demand_poll(key, message, retries)

        true ->
          case :ets.lookup(@poll_demand_table, key) do
            [] ->
              if :ets.insert_new(@poll_demand_table, {key, pid}) do
                if demand_generation?(pid) do
                  send(pid, message)

                  if demand_generation?(pid) do
                    :ok
                  else
                    :ets.match_delete(@poll_demand_table, {key, pid})
                    retry_demand_poll(key, message, retries)
                  end
                else
                  :ets.match_delete(@poll_demand_table, {key, pid})
                  retry_demand_poll(key, message, retries)
                end
              else
                retry_demand_poll(key, message, retries)
              end

            [{^key, ^pid}] ->
              if demand_generation?(pid),
                do: :ok,
                else: retry_demand_poll(key, message, retries)

            [{^key, stale_pid}] ->
              :ets.match_delete(@poll_demand_table, {key, stale_pid})
              retry_demand_poll(key, message, retries)
          end
      end
    rescue
      ArgumentError -> retry_demand_poll(key, message, retries)
    end
  end

  defp demand_generation?(pid) do
    Process.whereis(__MODULE__) == pid and :ets.info(@poll_demand_table, :owner) == pid and
      Process.alive?(pid)
  end

  defp retry_demand_poll(key, message, retries) do
    Process.sleep(1)
    send_demand_poll(key, message, retries - 1)
  end

  defp clear_poll_demand(key) do
    try do
      :ets.match_delete(@poll_demand_table, {key, self()})
    rescue
      ArgumentError -> :ok
    end
  end

  # Reasons where terminate/2 ran (or nothing abnormal happened), so the
  # orchestrator already finalized its run and released its checkout. The
  # runtime-stop shapes come from `Orchestrator.stop/2` callers, which go
  # through GenServer.stop and therefore always run terminate/2.
  defp graceful_down_reason?(:normal), do: true
  defp graceful_down_reason?(:shutdown), do: true
  defp graceful_down_reason?({:shutdown, _detail}), do: true
  defp graceful_down_reason?({:runtime_stop, _detail}), do: true
  defp graceful_down_reason?(:operator_stop), do: true
  defp graceful_down_reason?(:issue_terminal), do: true
  defp graceful_down_reason?(:issue_deleted), do: true
  defp graceful_down_reason?(_reason), do: false

  defp monitor_adapter_workers(state, issue_id, workers, reason, action) do
    {reason, action} = cleanup_precedence(state.monitors, issue_id, reason, action)

    monitors =
      Enum.into(state.monitors, %{}, fn
        {ref, {:adapter_cleanup, ^issue_id, _old_reason, _old_action}} ->
          {ref, {:adapter_cleanup, issue_id, reason, action}}

        entry ->
          entry
      end)

    monitors =
      workers
      |> Enum.uniq()
      |> Enum.reduce(monitors, fn worker, monitors ->
        Map.put(monitors, Process.monitor(worker), {:adapter_cleanup, issue_id, reason, action})
      end)

    %{
      state
      | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id),
        monitors: monitors
    }
  end

  defp cleanup_precedence(monitors, issue_id, reason, :crash) do
    Enum.find_value(monitors, {reason, :crash}, fn
      {_ref, {:adapter_cleanup, ^issue_id, stop_reason, :stop}} -> {stop_reason, :stop}
      _ -> nil
    end)
  end

  defp cleanup_precedence(_monitors, _issue_id, reason, :stop), do: {reason, :stop}

  defp adapter_cleanup_pending?(monitors, issue_id) do
    Enum.any?(monitors, fn
      {_ref, {:adapter_cleanup, ^issue_id, _reason, _action}} -> true
      _ -> false
    end)
  end

  defp finish_adapter_cleanup(state, monitors, issue_id, _reason, :stop) do
    {:noreply, reconcile_issue_tracking(%{state | monitors: monitors}, issue_id)}
  end

  defp finish_adapter_cleanup(state, monitors, issue_id, reason, :crash) do
    release_crashed_session_issue(issue_id, reason)
    {:noreply, reconcile_issue_tracking(%{state | monitors: monitors}, issue_id)}
  end

  defp reconcile_issue_tracking(%State{} = state, issue_id) do
    cond do
      adapter_cleanup_pending?(state.monitors, issue_id) ->
        %{state | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id)}

      live_orchestrator?(issue_id) ->
        {ref, ids} =
          state.tracking_retry ||
            {:erlang.start_timer(@adapter_ledger_retry_ms, self(), :retry_issue_tracking),
             MapSet.new()}

        %{
          state
          | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id),
            tracking_retry: {ref, MapSet.put(ids, issue_id)}
        }

      true ->
        remove_issue_tracking(state, issue_id)
    end
  end

  defp recheck_existing(issue_id, %State{} = state) do
    if MapSet.member?(state.running_issue_ids, issue_id) do
      reconcile_issue_tracking(state, issue_id)
    else
      remove_issue_tracking(state, issue_id)
    end
  end

  defp remove_issue_tracking(%State{} = state, issue_id) do
    tracking_retry =
      case state.tracking_retry do
        nil -> nil
        {ref, ids} -> {ref, MapSet.delete(ids, issue_id)}
      end

    %{
      state
      | running_issue_ids: MapSet.delete(state.running_issue_ids, issue_id),
        running_classes: Map.delete(state.running_classes, issue_id),
        tracking_retry: tracking_retry
    }
  end

  defp safe_stop_issue_for_retry(issue_id, reason) do
    stop_issue(issue_id, reason)
  rescue
    error ->
      Logger.warning("[Dispatcher] deferred issue cleanup will retry",
        component: "dispatcher",
        issue_id: issue_id,
        error: Exception.message(error)
      )

      {:error, :retry}
  catch
    :exit, exit_reason ->
      Logger.warning("[Dispatcher] deferred issue cleanup exited and will retry",
        component: "dispatcher",
        issue_id: issue_id,
        error: inspect(exit_reason)
      )

      {:error, :retry}
  end

  defp release_crashed_session_issue(issue_id, reason) do
    Logger.warning(
      "[Dispatcher] orchestrator for issue #{issue_id} went down (#{inspect(reason)}); checking for stranded checkout"
    )

    # Only clean up when the crashed session actually stranded the issue —
    # a replacement orchestrator means someone else owns it now. Registry
    # cleanup is async relative to our DOWN message, so a still-listed-but-
    # dead pid counts as "no orchestrator".
    if live_orchestrator?(issue_id) do
      :ok
    else
      # Snapshot active runs once. Never call cancel_active_runs_for_issue —
      # that terminalizes *every* active run for the issue (including a
      # successor that raced in after the first live check) and can unlock a
      # successor-bound checkout via clear_checkout_lock_for_run.
      pre_crash_runs = active_runs_for_issue(issue_id)
      recovery_now = DateTime.utc_now() |> DateTime.truncate(:second)
      {:ok, recovery_cutoff} = Cympho.HeartbeatEngine.recovery_cutoff(now: recovery_now)
      recovery_opts = [now: recovery_now, stale_cutoff: recovery_cutoff]

      # Unbound stranded checkout only. A bound checkout_run_id may be a
      # successor that claimed ownership before this DOWN handler ran — a
      # fresh clear_checkout_lock would load that bind and wipe it. Bound
      # dead-session runs are terminalized by recover_orphaned_runs (poll/boot)
      # which clears via clear_checkout_lock_for_run.
      # Recover the exact pre-crash snapshots before considering an unbound
      # checkout. Durable age and Recovery's final source/cohort guard decide
      # whether even a currently-bound pre-crash run is safe to terminalize.
      Enum.each(pre_crash_runs, fn run ->
        recover_crashed_session_run(issue_id, run, recovery_opts)
      end)

      recover_crashed_session_checkout(issue_id)
    end
  rescue
    error ->
      Logger.error("[Dispatcher] crash-release failed for issue #{issue_id}: #{inspect(error)}")

      :ok
  end

  defp recover_crashed_session_run(issue_id, run, recovery_opts) do
    cond do
      live_orchestrator?(issue_id) ->
        :ok

      not durably_stale_run?(run, Keyword.fetch!(recovery_opts, :stale_cutoff)) ->
        Logger.info(
          "[Dispatcher] deferred crashed-session run #{run.id}: durable stale cutoff not reached"
        )

      true ->
        case Cympho.Recovery.recover_orphaned_run(run, recovery_opts) do
          {:ok, %{run: recovered, outcome: :recovered}} ->
            Logger.warning(
              "[Dispatcher] recovered crashed-session run #{run.id} (issue=#{issue_id}) → #{recovered.status}"
            )

          {:ok, %{outcome: :superseded}} ->
            Logger.info("[Dispatcher] crashed-session run #{run.id} superseded before recovery")

          {:ok, %{outcome: :deferred}} ->
            Logger.info("[Dispatcher] crashed-session run #{run.id} recovery deferred")

          {:ok, %{outcome: outcome}} when outcome in [:scheduled, :exhausted] ->
            Logger.info("[Dispatcher] crashed-session run #{run.id} recovery #{outcome}")

          {:error, :company_scope_required} ->
            Logger.warning(
              "[Dispatcher] skipped crashed-session run #{run.id} due to company scope validation"
            )

          {:error, recover_reason} ->
            Logger.error(
              "[Dispatcher] failed to recover crashed-session run #{run.id}: #{inspect(recover_reason)}"
            )
        end
    end
  end

  defp recover_crashed_session_checkout(issue_id) do
    unless live_orchestrator?(issue_id) or
             MapSet.member?(issue_ids_with_active_runs([issue_id]), issue_id) do
      case Issues.get_issue(issue_id) do
        {:ok, %Issue{status: :in_progress, checkout_run_id: nil} = issue} ->
          case Cympho.Recovery.recover_orphaned_issue(issue) do
            {:ok, %{outcome: :recovered}} ->
              Logger.warning(
                "[Dispatcher] released issue #{issue_id} after orchestrator crash (assignee preserved)"
              )

            {:ok, %{outcome: :superseded}} ->
              Logger.info(
                "[Dispatcher] skipped crash release for issue #{issue_id}: checkout already claimed by successor"
              )

            {:ok, %{outcome: outcome}} when outcome in [:scheduled, :exhausted] ->
              Logger.info("[Dispatcher] crash checkout recovery for issue #{issue_id} #{outcome}")

            {:error, release_reason} ->
              Logger.error(
                "[Dispatcher] failed to release issue #{issue_id} after orchestrator crash: #{inspect(release_reason)}"
              )
          end

        {:ok, %Issue{status: :in_progress, checkout_run_id: bound}} when is_binary(bound) ->
          Logger.info(
            "[Dispatcher] skipped crash checkout clear for issue #{issue_id}: run #{bound} still bound (successor or in-flight session)"
          )

        _ ->
          :ok
      end
    end
  end

  defp durably_stale_run?(%Run{status: status} = run, %DateTime{} = cutoff)
       when status in ["pending", "queued", "running"],
       do: Cympho.HeartbeatEngine.run_stale_before?(run, cutoff)

  defp durably_stale_run?(_run, _cutoff), do: false

  defp active_runs_for_issue(issue_id) when is_binary(issue_id) do
    from(r in Run,
      where: r.issue_id == ^issue_id and r.status in ["pending", "queued", "running"],
      order_by: [asc: r.inserted_at]
    )
    |> Cympho.Repo.all()
  end

  defp active_runs_for_issue(_issue_id), do: []

  defp stop_company_runtime(company_id, reason, running_issue_ids, requester \\ self()) do
    issues = company_runtime_issues(company_id, running_issue_ids)
    deadline_ms = company_stop_deadline_ms()

    task =
      Task.async(fn ->
        stop_runtime_issues_parallel(issues, reason, requester, deadline_ms)
      end)

    # The task is monitored by Task.yield/2; unlink it so an unexpected worker
    # failure cannot take down an orchestrator caller or runtime-control request.
    Process.unlink(task.pid)

    case Task.yield(task, deadline_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        result

      {:exit, exit_reason} ->
        defer_company_stop_retry(issues, reason, requester)
        |> add_stop_error(nil, {:company_stop_worker_failed, exit_reason})

      nil ->
        defer_company_stop_retry(issues, reason, requester)
        |> add_stop_error(nil, {:company_stop_deadline_exceeded, deadline_ms})
    end
  end

  defp stop_runtime_issues_parallel([], reason, requester, _deadline_ms),
    do: empty_stop_result(reason, requester)

  defp stop_runtime_issues_parallel(issues, reason, requester, deadline_ms) do
    max_concurrency = min(length(issues), company_stop_max_concurrency())

    issues
    |> Task.async_stream(
      fn issue -> stop_runtime_issue(issue, empty_stop_result(reason, requester)) end,
      max_concurrency: max_concurrency,
      ordered: true,
      timeout: deadline_ms,
      on_timeout: :kill_task
    )
    |> Enum.reduce(empty_stop_result(reason, requester), fn
      {:ok, result}, acc -> merge_stop_results(acc, result)
      {:exit, task_reason}, acc -> add_stop_error(acc, nil, {:issue_stop_failed, task_reason})
    end)
  end

  defp defer_company_stop_retry(issues, reason, requester) do
    issue_ids = Enum.map(issues, & &1.id)

    if dispatcher = Process.whereis(__MODULE__) do
      Enum.each(issue_ids, &send(dispatcher, {:retry_issue_cleanup, &1, reason}))
    end

    %{
      empty_stop_result(reason, requester)
      | issue_ids: issue_ids,
        deferred_issue_ids: issue_ids
    }
  end

  defp company_stop_deadline_ms do
    :cympho
    |> Application.get_env(:orchestrator, [])
    |> Keyword.get(:company_stop_deadline_ms, @default_company_stop_deadline_ms)
    |> positive_integer_or(@default_company_stop_deadline_ms)
  end

  defp company_stop_max_concurrency do
    :cympho
    |> Application.get_env(:orchestrator, [])
    |> Keyword.get(:company_stop_max_concurrency, @default_company_stop_max_concurrency)
    |> positive_integer_or(@default_company_stop_max_concurrency)
  end

  defp positive_integer_or(value, _default) when is_integer(value) and value > 0, do: value
  defp positive_integer_or(_value, default), do: default

  defp merge_stop_results(acc, result) do
    numeric_keys = [
      :orchestrators_stopped,
      :adapter_sessions_cancel_requested,
      :adapter_sessions_cancel_confirmed,
      :adapter_sessions_still_registered,
      :issues_released,
      :runs_cancelled,
      :agents_idled
    ]

    acc =
      Enum.reduce(numeric_keys, acc, fn key, merged ->
        Map.update!(merged, key, &(&1 + Map.fetch!(result, key)))
      end)

    %{
      acc
      | issue_ids: acc.issue_ids ++ result.issue_ids,
        deferred_issue_ids: acc.deferred_issue_ids ++ result.deferred_issue_ids,
        errors: acc.errors ++ result.errors
    }
  end

  defp dispatcher_running_issue_ids(pid) do
    pid
    |> GenServer.call(:running_issue_ids, @dispatcher_snapshot_timeout_ms)
    |> MapSet.new()
  catch
    :exit, reason ->
      Logger.warning("[Dispatcher] could not snapshot running issues before company stop",
        component: "dispatcher",
        error: inspect(reason)
      )

      MapSet.new()
  end

  # `requester` is the process that asked for the stop. When it turns out to be
  # one of the orchestrators being stopped, that orchestrator is blocked waiting
  # on this very call and must be signalled asynchronously instead.
  defp empty_stop_result(reason, requester \\ self()) do
    %{
      reason: to_string(reason),
      requester: requester,
      issue_ids: [],
      orchestrators_stopped: 0,
      adapter_sessions_cancel_requested: 0,
      adapter_sessions_cancel_confirmed: 0,
      adapter_sessions_still_registered: 0,
      issues_released: 0,
      runs_cancelled: 0,
      agents_idled: 0,
      errors: [],
      deferred_issue_ids: []
    }
  end

  defp company_runtime_issues(company_id, running_issue_ids) do
    tracked_ids = MapSet.to_list(running_issue_ids)

    query =
      case tracked_ids do
        [] ->
          from i in Issue,
            where: i.company_id == ^company_id and i.status == ^:in_progress,
            order_by: [asc: i.updated_at, asc: i.id]

        ids ->
          from i in Issue,
            where: i.company_id == ^company_id and (i.status == ^:in_progress or i.id in ^ids),
            order_by: [asc: i.updated_at, asc: i.id]
      end

    Cympho.Repo.all(query)
  end

  defp issue_runtime_issues(issue_id) do
    Cympho.Repo.all(
      from i in Issue,
        where: i.id == ^issue_id,
        order_by: [asc: i.updated_at, asc: i.id]
    )
  end

  defp stop_runtime_issue(%Issue{} = issue, acc) do
    acc =
      acc
      |> track_issue(issue.id)
      |> maybe_stop_orchestrator(issue.id, {:runtime_stop, acc.reason})

    acc =
      if issue.id not in acc.deferred_issue_ids do
        defer_issue_adapter_workers(acc, issue.id, {:runtime_stop, acc.reason})
      else
        acc
      end

    if issue.id in acc.deferred_issue_ids do
      acc
    else
      acc
      |> maybe_release_issue(issue)
      |> cancel_issue_runs(issue.id)
      |> release_issue_environment(issue)
      |> idle_agent(issue.assignee_id)
    end
  end

  defp release_issue_environment(acc, %Issue{} = issue) do
    _ =
      Workspaces.cancel_and_release_for_issue(issue, %{
        reason: "dispatcher_stop_#{acc.reason}",
        company_id: issue.company_id
      })

    acc
  rescue
    error ->
      Logger.warning(
        "[Dispatcher] environment cancel/release failed during issue stop",
        component: "dispatcher",
        issue_id: issue.id,
        company_id: issue.company_id,
        error: Exception.message(error)
      )

      acc
  end

  defp track_issue(acc, issue_id), do: %{acc | issue_ids: [issue_id | acc.issue_ids]}

  defp maybe_stop_orchestrator(acc, issue_id, reason) do
    case Orchestrator.whereis(issue_id) do
      nil ->
        acc

      pid when pid == acc.requester ->
        # Re-entrant stop. A budget hard-stop is recorded at the end of an agent
        # turn, inside the orchestrator process, and reaches
        # `Companies.stop_company_runtime/2` → `Dispatcher.stop_company/2`. Stopping
        # that orchestrator synchronously here would block the global Dispatcher
        # against the very process waiting on it: `get_session_state/1` burns its
        # 5s timeout, `GenServer.stop/2` waits `:infinity`, and every other tenant's
        # dispatch stalls until the caller's own 15s timeout fires. The
        # orchestrator handles `{:stop_orchestrator, reason}` as soon as its call
        # returns, which is the same shutdown path with no mutual wait.
        send(pid, {:stop_orchestrator, reason})

        acc
        |> Map.update!(:orchestrators_stopped, &(&1 + 1))
        |> defer_issue_adapter_workers(issue_id, reason)

      _pid ->
        session_id = issue_id |> Orchestrator.get_session_state() |> adapter_session_id()
        registered_before_stop? = adapter_session_registered?(session_id)

        try do
          :ok = Orchestrator.stop(issue_id, reason)

          acc =
            acc
            |> Map.update!(:orchestrators_stopped, &(&1 + 1))
            |> record_adapter_session_stop(issue_id, session_id, registered_before_stop?)

          if issue_id in acc.deferred_issue_ids,
            do: acc,
            else: defer_issue_adapter_workers(acc, issue_id, reason)
        catch
          :exit, reason ->
            add_stop_error(acc, issue_id, {:orchestrator_stop_failed, reason})
        end
    end
  end

  defp adapter_session_id(%{session_id: session_id}), do: session_id
  defp adapter_session_id(_state), do: nil

  defp adapter_session_registered?(nil), do: false
  defp adapter_session_registered?(session_id), do: Cympho.AdapterSessions.registered?(session_id)

  defp record_adapter_session_stop(acc, _issue_id, _session_id, false), do: acc

  defp record_adapter_session_stop(acc, issue_id, session_id, true) do
    if adapter_session_cleared?(session_id) do
      acc
      |> Map.update!(:adapter_sessions_cancel_requested, &(&1 + 1))
      |> Map.update!(:adapter_sessions_cancel_confirmed, &(&1 + 1))
    else
      defer_issue_adapter_workers(acc, issue_id, {:runtime_stop, acc.reason})
      |> add_stop_error(issue_id, {:adapter_session_still_registered, inspect(session_id)})
    end
  end

  defp adapter_session_cleared?(session_id, attempts \\ @adapter_stop_confirm_attempts)

  defp adapter_session_cleared?(session_id, 0),
    do: not Cympho.AdapterSessions.registered?(session_id)

  defp adapter_session_cleared?(session_id, attempts) do
    if Cympho.AdapterSessions.registered?(session_id) do
      Process.sleep(@adapter_stop_confirm_sleep_ms)
      adapter_session_cleared?(session_id, attempts - 1)
    else
      true
    end
  end

  defp maybe_defer_adapter_cleanup_for_worker(issue_id, worker_pid, reason) do
    if dispatcher = Process.whereis(__MODULE__) do
      send(dispatcher, {:defer_adapter_cleanup, issue_id, worker_pid, reason})
    end

    :ok
  end

  defp defer_issue_adapter_workers(acc, issue_id, reason) do
    case Cympho.AdapterSessions.cancel_for_issue(issue_id, reason) do
      {:ok, []} ->
        acc

      {:ok, workers} ->
        Enum.each(workers, &maybe_defer_adapter_cleanup_for_worker(issue_id, &1, reason))

        acc
        |> Map.update!(:adapter_sessions_cancel_requested, &(&1 + length(workers)))
        |> Map.update!(:adapter_sessions_still_registered, &(&1 + length(workers)))
        |> Map.update!(:deferred_issue_ids, fn ids -> Enum.uniq([issue_id | ids]) end)

      {:error, :not_started} ->
        if dispatcher = Process.whereis(__MODULE__) do
          send(dispatcher, {:retry_issue_cleanup, issue_id, reason})
        end

        Map.update!(acc, :deferred_issue_ids, fn ids -> Enum.uniq([issue_id | ids]) end)
    end
  end

  defp maybe_release_issue(acc, %Issue{status: :in_progress} = issue) do
    case Issues.force_release_issue(issue, :todo) do
      {:ok, _updated} ->
        %{acc | issues_released: acc.issues_released + 1}

      {:error, reason} ->
        add_stop_error(acc, issue.id, {:issue_release_failed, reason})
    end
  end

  defp maybe_release_issue(acc, _issue), do: acc

  defp cancel_issue_runs(acc, issue_id) do
    runs =
      Cympho.Repo.all(
        from r in Run,
          where: r.issue_id == ^issue_id and r.status in ["pending", "queued", "running"],
          order_by: [asc: r.inserted_at]
      )

    Enum.reduce(runs, acc, fn run, acc ->
      case HeartbeatEngine.cancel_run(run) do
        {:ok, _updated} ->
          %{acc | runs_cancelled: acc.runs_cancelled + 1}

        {:error, reason} ->
          add_stop_error(acc, issue_id, {:run_cancel_failed, run.id, reason})
      end
    end)
  end

  defp idle_agent(acc, nil), do: acc

  defp idle_agent(acc, agent_id) do
    case Agents.get_agent(agent_id) do
      {:ok, %{status: :terminated}} ->
        acc

      {:ok, agent} ->
        case Agents.update_agent(agent, %{status: :idle}) do
          {:ok, _updated} -> %{acc | agents_idled: acc.agents_idled + 1}
          {:error, reason} -> add_stop_error(acc, nil, {:agent_idle_failed, agent_id, reason})
        end

      {:error, reason} ->
        add_stop_error(acc, nil, {:agent_lookup_failed, agent_id, reason})
    end
  end

  defp add_stop_error(acc, issue_id, reason) do
    error = %{issue_id: issue_id, reason: inspect(reason)}
    %{acc | errors: [error | acc.errors]}
  end

  defp do_poll(%State{} = state, company_id \\ nil) do
    :telemetry.execute([:cympho, :dispatcher, :poll], %{count: 1}, %{company_id: company_id})

    # Periodic reclaim: boot-only recovery left live-node strands until restart.
    # Same helpers the watchdog tick / handle_continue(:recover_orphans) use so
    # either cadence covers the other — including zombie runs that pin issues
    # out of reclaim when recover_orphaned_runs is skipped.
    _ = Cympho.Recovery.process_due(limit: 50)
    recover_orphaned_runs()
    _ = recover_orphaned_in_progress()
    _ = recover_stale_checkouts()

    state
    |> prune_stale_retries()
    |> reconcile_running()
    |> fetch_and_dispatch(company_id)
  end

  # Retry entries are deleted on successful dispatch, but issues that get
  # cancelled/completed/deleted while backing off would leave their entries
  # in the map forever. An entry whose retry window elapsed more than two
  # max-backoff periods ago means the issue stopped being a candidate —
  # drop it. If it becomes runnable again it simply restarts at attempt 1.
  defp prune_stale_retries(%State{retry_attempts: retries} = state)
       when map_size(retries) == 0,
       do: state

  defp prune_stale_retries(%State{retry_attempts: retries} = state) do
    cutoff = :os.system_time(:millisecond) - 2 * @max_backoff_ms

    %{
      state
      | retry_attempts: Map.filter(retries, fn {_id, entry} -> entry.next_retry_at > cutoff end)
    }
  end

  defp reconcile_running(%State{running_issue_ids: running} = state) do
    if MapSet.size(running) == 0 do
      state
    else
      do_reconcile_running(state)
    end
  end

  defp do_reconcile_running(%State{running_issue_ids: running} = state) do
    controllers = Map.new(running, fn issue_id -> {issue_id, Orchestrator.whereis(issue_id)} end)

    stopped_issues =
      Cympho.Repo.all(
        from i in Issue,
          where: i.id in ^MapSet.to_list(running) and i.status in ^@terminal_states
      )

    Enum.reduce(stopped_issues, state, fn issue, acc ->
      _ = stop_terminal_owner(issue, Map.get(controllers, issue.id))
      reconcile_issue_tracking(acc, issue.id)
    end)
  end

  defp stop_terminal_owner(%Issue{id: issue_id} = snapshot, pid) when is_pid(pid) do
    with ^pid <- Orchestrator.whereis(issue_id),
         %{issue_id: ^issue_id, agent_id: agent_id, run_id: run_id} <-
           GenServer.call(pid, :get_session_state, 5_000),
         {:ok, true} <-
           Cympho.Repo.transaction(fn ->
             current =
               Cympho.Repo.one(
                 from i in Issue, where: i.id == ^issue_id, lock: "FOR UPDATE SKIP LOCKED"
               )

             current == snapshot and current.status in @terminal_states and
               (current.assignee_id == agent_id or
                  (is_nil(current.assignee_id) and is_nil(current.checkout_run_id) and
                     is_nil(current.checked_out_at))) and
               is_binary(agent_id) and
               (is_nil(current.checkout_run_id) or current.checkout_run_id == run_id) and
               Orchestrator.whereis(issue_id) == pid
           end) do
      Orchestrator.stop_owned(pid, agent_id, run_id, :issue_terminal)
    else
      _ -> :ok
    end
  catch
    :exit, {:timeout, {GenServer, :call, [^pid, :get_session_state, 5_000]}} ->
      Logger.warning("[Dispatcher] controller of a finished task did not answer; stop skipped",
        component: "dispatcher",
        issue_id: issue_id
      )

      :ok

    :exit, _ ->
      :ok
  end

  defp stop_terminal_owner(_snapshot, _pid), do: :ok

  defp fetch_and_dispatch(%State{} = state, company_id) do
    admission_server = runtime_admission_server(state)
    admission_snapshot = safe_snapshot(admission_server)
    {available_total_slots, available_local_slots} = available_capacity(state, admission_snapshot)

    if available_total_slots <= 0 do
      state
    else
      {candidates, state} =
        fetch_candidate_issues(
          available_total_slots * 4,
          company_id,
          state,
          available_local_slots
        )

      state = %{state | poll_cursor: state.poll_cursor + 1}
      now = :os.system_time(:millisecond)

      # Per-company cap: count how many running issues belong to each
      # company, then drop candidates whose company has hit its
      # `max_concurrent_runs` limit. The count is updated as dispatches
      # succeed within this poll so a single poll cannot burst a company past
      # its cap. A company with a running hands-off run is capped at its seats
      # plus the CEO instead, read once per poll from the run rows (spec 5.4).
      # Nothing is written to governance_config; the override is refreshed
      # on the next poll.
      running_by_company = running_issues_by_company(state.running_issue_ids)
      run_caps = GoalRuns.running_max_agents()

      ready_candidates =
        Enum.reject(candidates, fn issue ->
          MapSet.member?(state.running_issue_ids, issue.id) ||
            match?(%{next_retry_at: t} when t > now, Map.get(state.retry_attempts, issue.id))
        end)

      goal_allowances = goal_run_allowances(ready_candidates)

      {state, _by_company, _total_slots, _local_slots, _goal_allowances} =
        Enum.reduce_while(
          ready_candidates,
          {state, running_by_company, available_total_slots, available_local_slots,
           goal_allowances},
          fn
            _issue, {state, by_co, 0, local_slots, allowances} ->
              {:halt, {state, by_co, 0, local_slots, allowances}}

            issue, {state, by_co, total_slots, local_slots, allowances} ->
              if company_at_capacity?(issue, by_co, run_caps) or
                   goal_run_exhausted?(issue, allowances) do
                {:cont, {state, by_co, total_slots, local_slots, allowances}}
              else
                case preview_agent_for_issue(issue) do
                  {:error, :no_agent_available} ->
                    # Routing exclusion occurs before local capacity accounting;
                    # failed candidates do not consume local quota.
                    {new_state, next_allowances} = dispatch_issue(issue, state, allowances)

                    {:cont,
                     record_dispatch_outcome(
                       new_state,
                       next_allowances,
                       issue,
                       :local_process,
                       by_co,
                       total_slots,
                       local_slots
                     )}

                  {:ok, agent} ->
                    case Runtime.dispatchable?(issue, agent) do
                      {:error, {:runtime_admission_deferred, _reason}} ->
                        # Known local capacity / admission deferred at preflight time:
                        # defer without retry churn or backoff increment.
                        Logger.debug(
                          "[Dispatcher] Runtime admission deferred local issue #{issue.id}"
                        )

                        {:cont, {state, by_co, total_slots, local_slots, allowances}}

                      {:error, reason} ->
                        # Preflight exclusion occurs before local capacity accounting;
                        # failed candidates do not consume local quota.
                        Logger.warning(
                          "[Dispatcher] Runtime preflight blocked issue #{issue.id}: #{inspect(reason)}"
                        )

                        {new_state, next_allowances} = dispatch_issue(issue, state, allowances)
                        execution_class = execution_class_for_agent(agent)

                        {:cont,
                         record_dispatch_outcome(
                           new_state,
                           next_allowances,
                           issue,
                           execution_class,
                           by_co,
                           total_slots,
                           local_slots
                         )}

                      :ok ->
                        # Running/backoff/routing/preflight exclusions passed.
                        # Now local capacity accounting:
                        execution_class = execution_class_for_agent(agent)

                        if execution_class == :local_process and local_slots <= 0 do
                          Logger.debug(
                            "[Dispatcher] Local capacity saturated; deferring local issue #{issue.id}"
                          )

                          {:cont, {state, by_co, total_slots, local_slots, allowances}}
                        else
                          {new_state, next_allowances} = dispatch_issue(issue, state, allowances)

                          {:cont,
                           record_dispatch_outcome(
                             new_state,
                             next_allowances,
                             issue,
                             execution_class,
                             by_co,
                             total_slots,
                             local_slots
                           )}
                        end
                    end
                end
              end
          end
        )

      state
    end
  end

  defp record_dispatch_outcome(
         new_state,
         allowances,
         issue,
         fallback_class,
         by_co,
         total_slots,
         local_slots
       ) do
    if MapSet.member?(new_state.running_issue_ids, issue.id) do
      dispatched_class = Map.get(new_state.running_classes, issue.id, fallback_class)

      new_local_slots =
        if dispatched_class == :local_process,
          do: max(0, local_slots - 1),
          else: local_slots

      new_by_co =
        if issue.company_id do
          Map.update(by_co, issue.company_id, 1, &(&1 + 1))
        else
          by_co
        end

      {new_state, new_by_co, total_slots - 1, new_local_slots, allowances}
    else
      new_state =
        if issue.company_id && Map.has_key?(new_state.retry_attempts, issue.id) do
          new_cursors = Map.update(new_state.company_cursors, issue.company_id, 1, &(&1 + 1))
          %{new_state | company_cursors: new_cursors}
        else
          new_state
        end

      {new_state, by_co, total_slots, local_slots, allowances}
    end
  end

  defp running_issues_by_company(running_set) do
    case MapSet.to_list(running_set) do
      [] ->
        %{}

      ids ->
        Cympho.Repo.all(
          from i in Cympho.Issues.Issue,
            where: i.id in ^ids and not is_nil(i.company_id),
            group_by: i.company_id,
            select: {i.company_id, count(i.id)}
        )
        |> Map.new()
    end
  end

  defp company_at_capacity?(%Cympho.Issues.Issue{company_id: nil}, _by_co, _run_caps), do: false

  defp company_at_capacity?(%Cympho.Issues.Issue{company_id: company_id}, by_co, run_caps) do
    cap =
      case Map.fetch(run_caps, company_id) do
        {:ok, max_agents} ->
          max_agents + 1

        :error ->
          Cympho.Companies.runtime_limit(company_id, "max_concurrent_runs", default_company_cap())
      end

    Map.get(by_co, company_id, 0) >= cap
  end

  # The per-company default used to be the *global* cap, which made the check
  # dead code: fetch_and_dispatch/2 returns early once no slots remain, so a
  # company could never be seen holding all of them while candidates were still
  # being considered. Half the global cap leaves room for a second tenant by
  # default, and a company can still be given a different limit through its
  # governance config.
  defp default_company_cap do
    max(1, div(max_concurrent(), 2))
  end

  # How many candidates one company may contribute to a poll's window.
  defp per_company_window(limit), do: max(1, div(limit, 3))

  @doc """
  Maximum concurrent agent sessions this node will dispatch.

  Reads `config :cympho, :orchestrator, max_concurrent_agents: n` at runtime.
  With nothing configured it scales with the schedulers actually available
  rather than sitting at a compiled-in 3 for every install: agent runs spend
  their time waiting on an external CLI or API, not on CPU, so the useful
  number is a small multiple of the scheduler count.
  """
  def max_concurrent do
    :cympho
    |> Application.get_env(:orchestrator, [])
    |> Keyword.get(:max_concurrent_agents)
    |> case do
      value when is_integer(value) and value > 0 -> value
      _ -> default_max_concurrent()
    end
  end

  defp default_max_concurrent do
    schedulers = :erlang.system_info(:schedulers_online)
    min(max(schedulers * 2, 4), 32)
  end

  defp safe_snapshot(server) do
    if function_exported?(RuntimeAdmission, :snapshot, 1) do
      snapshot = RuntimeAdmission.snapshot(server)

      if snapshot.status == :unavailable and snapshot.reason == :host_memory_unknown do
        # Healthy cold/stale memory sampling refreshes via existing bounded admission path;
        # unavailable memory stays fail-closed.
        case RuntimeAdmission.available(:local_process, server) do
          :ok ->
            RuntimeAdmission.snapshot(server)

          _ ->
            snapshot
        end
      else
        snapshot
      end
    else
      %{
        status: :available,
        reason: nil,
        total_running: nil,
        max_total_runs: nil,
        local_running: nil,
        max_local_runs: nil,
        recovery_status: :ok
      }
    end
  rescue
    _ ->
      %{
        status: :available,
        reason: nil,
        total_running: nil,
        max_total_runs: nil,
        local_running: nil,
        max_local_runs: nil,
        recovery_status: :ok
      }
  end

  defp runtime_admission_server(%State{runtime_admission_server: server})
       when not is_nil(server),
       do: server

  defp runtime_admission_server(_state) do
    Application.get_env(:cympho, :runtime_admission_server, Cympho.RuntimeAdmission)
  end

  defp available_capacity(%State{running_issue_ids: running} = state, snapshot) do
    dispatcher_total_available = max(0, max_concurrent() - MapSet.size(running))

    cond do
      snapshot.recovery_status == :recovering ->
        {0, 0}

      snapshot.status == :unavailable and snapshot.reason == :admission_unavailable ->
        server = runtime_admission_server(state)

        if server_alive?(server) do
          {0, 0}
        else
          {dispatcher_total_available, default_max_local_runs()}
        end

      true ->
        total_admission_available =
          case snapshot.max_total_runs do
            max_total when is_integer(max_total) and max_total > 0 ->
              running_total = snapshot.total_running || 0
              max(0, max_total - running_total)

            _ ->
              dispatcher_total_available
          end

        available_total = min(dispatcher_total_available, total_admission_available)

        max_local =
          case snapshot.max_local_runs do
            max_l when is_integer(max_l) and max_l > 0 -> max_l
            _ -> default_max_local_runs()
          end

        local_admission_running = snapshot.local_running || 0
        local_dispatcher_running = count_running_local_processes(state)
        effective_local_running = max(local_admission_running, local_dispatcher_running)

        available_local =
          cond do
            snapshot.reason in [:local_slots_exhausted, :host_memory_low, :host_memory_unknown] ->
              0

            effective_local_running >= max_local ->
              0

            true ->
              max(0, max_local - effective_local_running)
          end

        {available_total, available_local}
    end
  end

  defp server_alive?(server) when is_pid(server), do: Process.alive?(server)

  defp server_alive?(server) when is_atom(server) do
    case Process.whereis(server) do
      pid when is_pid(pid) -> Process.alive?(pid)
      _ -> false
    end
  end

  defp server_alive?(_), do: false

  @doc false
  def count_running_local_processes(%State{running_issue_ids: running, running_classes: classes}) do
    Enum.count(classes, fn {issue_id, class} ->
      class == :local_process and MapSet.member?(running, issue_id)
    end)
  end

  defp default_max_local_runs do
    :cympho
    |> Application.get_env(:runtime_admission, [])
    |> Keyword.get(:max_local_runs, 1)
  end

  @doc false
  def candidate_execution_class(%Issue{} = issue) do
    case preview_agent_for_issue(issue) do
      {:ok, %Agent{} = agent} ->
        execution_class_for_agent(agent)

      _ ->
        case issue.assignee do
          %Agent{} = agent ->
            execution_class_for_agent(agent)

          _ ->
            if is_binary(issue.assignee_id) do
              case Cympho.Repo.get(Agent, issue.assignee_id) do
                %Agent{} = agent -> execution_class_for_agent(agent)
                _ -> :local_process
              end
            else
              :local_process
            end
        end
    end
  end

  @doc false
  def execution_class_for_agent(%Agent{} = agent) do
    case Cympho.Runtime.resolve_adapter_config(agent) do
      {:ok, module, _config} ->
        Adapter.execution_class(module)

      _ ->
        case Adapters.resolve(agent) do
          {:ok, module, _config} ->
            Adapter.execution_class(module)

          _ ->
            Adapter.execution_class(agent.adapter)
        end
    end
  rescue
    _ -> :local_process
  catch
    _, _ -> :local_process
  end

  # Runnability — issue-level runtime pause, an unresolved blocker, low-power
  # mode — cannot be expressed in the SQL where clause, so it is filtered in
  # Elixir after the LIMIT. Fetching a single page therefore lets non-runnable
  # issues at the head of the *global* priority order starve dispatch for every
  # tenant, indefinitely: nothing clears a runtime pause on a timer, and a
  # budget hard stop sets that flag automatically, so this is not only operator
  # error. Walking a bounded number of pages makes a run of non-runnable issues
  # cost a few more rows instead of all dispatch.
  @candidate_pages 5

  # How many tenants one global poll will look at. Bounded so a large install
  # does not run a query per company on every tick; the rotation cursor makes
  # sure the ones skipped this poll lead the next one.
  @companies_per_poll 25

  # A company-scoped poll has one tenant by definition, so it keeps the plain
  # globally-ordered scan with per-company progress retained across polls.
  defp fetch_candidate_issues(limit, company_id, %State{} = state, available_local_slots)
       when is_binary(company_id) do
    start_offset = Map.get(state.company_cursors, company_id, 0)

    {runnable_with_offsets, next_cursor_no_candidates} =
      fetch_runnable(
        candidate_query(company_id),
        limit,
        start_offset,
        available_local_slots,
        state
      )

    new_cursor =
      case runnable_with_offsets do
        [] -> next_cursor_no_candidates
        [{_first_issue, first_offset} | _] -> first_offset
      end

    candidates = Enum.map(runnable_with_offsets, fn {issue, _offset} -> issue end)
    new_company_cursors = Map.put(state.company_cursors, company_id, new_cursor)
    {candidates, %{state | company_cursors: new_company_cursors}}
  end

  # Candidates were selected from one globally priority-ordered window. A tenant
  # holding the top rows of that window starved every other tenant outright:
  # nobody else's issues were even loaded, so rejecting the busy tenant's
  # candidates admitted no one and the slots went unused. Companies are now
  # discovered independently of that order and drawn from round-robin, so one
  # backlog cannot consume the window. Priority order is preserved *within* a
  # company; across companies the policy is fair share, which is the point.
  #
  # Bounded issue scans retain per-company progress across polls in stable row units
  # so eligible gateways behind locally saturated predecessors are eventually reachable.
  # Prefetched candidates that are not considered do not advance the cursor.
  defp fetch_candidate_issues(limit, nil, %State{} = state, available_local_slots) do
    per_company = per_company_window(limit)

    company_ids = candidate_company_ids(limit, state.poll_cursor)

    {candidate_groups, new_company_cursors} =
      Enum.map_reduce(company_ids, state.company_cursors, fn company_id, cursors ->
        start_offset = Map.get(cursors, company_id, 0)

        {runnable_with_offsets, next_cursor_no_candidates} =
          fetch_runnable(
            candidate_query(company_id),
            per_company,
            start_offset,
            available_local_slots,
            state
          )

        new_cursor =
          case runnable_with_offsets do
            [] -> next_cursor_no_candidates
            [{_first_issue, first_offset} | _] -> first_offset
          end

        issues = Enum.map(runnable_with_offsets, fn {issue, _offset} -> issue end)
        {issues, Map.put(cursors, company_id, new_cursor)}
      end)

    candidates =
      candidate_groups
      |> interleave()
      |> Enum.take(limit)

    {candidates, %{state | company_cursors: new_company_cursors}}
  end

  defp fetch_runnable(query, limit, start_offset, available_local_slots, state) do
    now = :os.system_time(:millisecond)

    Enum.reduce_while(
      0..(@candidate_pages - 1),
      {[], start_offset},
      fn page_offset, {acc, _cursor} ->
        offset = start_offset + page_offset * limit

        rows =
          query
          |> limit(^limit)
          |> offset(^offset)
          |> Cympho.Repo.all()

        page_runnable =
          rows
          |> Enum.with_index()
          |> Enum.filter(fn {issue, _idx} ->
            runnable_candidate?(issue) and
              not MapSet.member?(state.running_issue_ids, issue.id) and
              not match?(
                %{next_retry_at: t} when t > now,
                Map.get(state.retry_attempts, issue.id)
              ) and
              not planning_held_by_other?(issue) and
              not locally_saturated?(issue, available_local_slots)
          end)
          |> Enum.map(fn {issue, idx} -> {issue, offset + idx} end)

        runnable =
          (acc ++ page_runnable)
          |> Enum.uniq_by(fn {issue, _offset} -> issue.id end)

        cond do
          # Enough to fill the slots this poll can use.
          length(runnable) >= limit ->
            next_p = if length(rows) < limit, do: 0, else: offset + limit
            {:halt, {Enum.take(runnable, limit), next_p}}

          # Short page means the candidate set is exhausted.
          length(rows) < limit ->
            # Exhaustion-wrap: wrap cursor back to 0.
            {:halt, {runnable, 0}}

          page_offset == @candidate_pages - 1 ->
            # Reached candidate page scan bound
            {:halt, {runnable, offset + limit}}

          true ->
            {:cont, {runnable, offset + limit}}
        end
      end
    )
  end

  defp locally_saturated?(issue, available_local_slots) do
    if is_integer(available_local_slots) and available_local_slots <= 0 do
      case preview_agent_for_issue(issue) do
        {:ok, agent} ->
          if execution_class_for_agent(agent) == :local_process do
            case Runtime.dispatchable?(issue, agent) do
              :ok -> true
              {:error, {:runtime_admission_deferred, _}} -> true
              _ -> false
            end
          else
            false
          end

        _ ->
          false
      end
    else
      false
    end
  end

  # Every company with work that could dispatch, found without consulting the
  # global priority order. Ordered by id and rotated by a per-poll cursor so a
  # bounded slice still gives every tenant a turn.
  defp candidate_company_ids(limit, cursor) do
    ids =
      candidate_query(nil)
      |> exclude(:preload)
      |> exclude(:order_by)
      |> distinct(true)
      |> select([i], i.company_id)
      |> order_by([i], asc: i.company_id)
      |> Cympho.Repo.all()

    ids
    |> rotate(cursor)
    |> Enum.take(max(@companies_per_poll, limit))
  end

  defp rotate([], _cursor), do: []

  defp rotate(list, cursor) do
    offset = rem(cursor, length(list))
    Enum.drop(list, offset) ++ Enum.take(list, offset)
  end

  # Round-robin so the dispatch reduce alternates tenants instead of spending
  # every slot on whichever company happened to sort first.
  defp interleave(groups) do
    groups = Enum.reject(groups, &(&1 == []))

    case groups do
      [] ->
        []

      _ ->
        heads = Enum.map(groups, &hd/1)
        tails = groups |> Enum.map(&tl/1) |> Enum.reject(&(&1 == []))
        heads ++ interleave(tails)
    end
  end

  @doc false
  # Public for testing — ids the automatic poll would consider for one company.
  def candidate_ids(company_id) when is_binary(company_id) do
    company_id
    |> candidate_query()
    |> exclude(:preload)
    |> select([i], i.id)
    |> Cympho.Repo.all()
  end

  defp candidate_query(company_id) do
    active_states = @active_states

    # Hands-off runs (spec 5.5): a goal whose newest run is paused, ended and
    # not acknowledged, or running past its date, run total or spend is closed,
    # and its tasks are not candidates. Embed GoalRuns.closed_goal_ids_query/0
    # directly. A goal that never had a run is never closed, so a company with
    # no run selects what it did before. Separately exclude every ended run's
    # planning task, even if its goal has reopened; the subquery selects no NULLs.
    closed_goal_ids = GoalRuns.closed_goal_ids_query()
    ended_planning_issue_ids = GoalRuns.ended_planning_issue_ids_query()

    query =
      from i in Cympho.Issues.Issue,
        as: :issue,
        left_join: c in Company,
        on: c.id == i.company_id,
        where:
          i.status in ^active_states or
            (i.status == ^:blocked and
               exists(
                 from w in AgentWake,
                   where:
                     w.issue_id == parent_as(:issue).id and
                       w.status == "pending" and
                       w.reason in ^["escalation_from_subordinate", "issue_children_completed"] and
                       (is_nil(parent_as(:issue).assignee_id) or
                          w.agent_id == parent_as(:issue).assignee_id)
               )),
        where: not is_nil(i.company_id) and c.status == "active",
        where: is_nil(i.goal_id) or i.goal_id not in subquery(closed_goal_ids),
        where: i.id not in subquery(ended_planning_issue_ids)

    query =
      if company_id do
        where(query, [i, _c], i.company_id == ^company_id)
      else
        query
      end

    query =
      case dispatch_only_issue_id() do
        issue_id when is_binary(issue_id) and issue_id != "" ->
          where(query, [i, _c], i.id == ^issue_id)

        _ ->
          query
      end

    query
    |> preload([:blocked_by, :assignee, :company])
    |> Issues.order_for_dispatch()
  end

  # Unscoped issues are never dispatchable (fail-closed tenancy).
  defp runtime_mode_allows_issue?(%Issue{company_id: nil}), do: false

  defp runtime_mode_allows_issue?(%Issue{company: %Company{} = company, priority: priority}) do
    not Companies.low_power?(company) or priority in @low_power_priorities
  end

  defp runtime_mode_allows_issue?(%Issue{company_id: company_id}) when is_binary(company_id),
    do: true

  defp runtime_mode_allows_issue?(_issue), do: false

  # Blocked issues are only dispatcher-eligible when a resume wake is pending
  # (escalation to a manager, or children-completed after soft-park).
  # Do not include runtime_retry here — those issues are released to :todo.
  # An assigned issue needs its own assignee's wake: the turn goes to the
  # assignee and consumes only that agent's wakes, so a previous assignee's
  # wake would admit the issue again after every turn. `candidate_query/1` and
  # `BacklogPlanner.moving_goal_work_query/2` carry the same condition.
  defp pending_blocked_resume_wake?(issue_id) when is_binary(issue_id) do
    Cympho.Repo.exists?(
      from w in AgentWake,
        join: i in Cympho.Issues.Issue,
        on: i.id == w.issue_id,
        where:
          w.issue_id == ^issue_id and
            w.status == "pending" and
            w.reason in ^["escalation_from_subordinate", "issue_children_completed"] and
            (is_nil(i.assignee_id) or w.agent_id == i.assignee_id)
    )
  end

  defp pending_blocked_resume_wake?(_issue_id), do: false

  defp dispatch_only_issue_id do
    :cympho
    |> Application.get_env(:orchestrator, [])
    |> Keyword.get(:only_issue_id)
  end

  # Anything older than this with an `assigned_role` is a stalled wakeup —
  # the wakeup queue should have caused us to pick it up far sooner.
  @stalled_wakeup_threshold_ms 60_000

  defp dispatch_issue(%Cympho.Issues.Issue{} = issue, %State{} = state, goal_allowances) do
    if MapSet.member?(state.running_issue_ids, issue.id) do
      {state, goal_allowances}
    else
      maybe_emit_stalled_wakeup(issue)

      case agent_for_issue(issue) do
        {:ok, agent} ->
          required_role = Router.infer_role(issue)

          case Runtime.dispatchable?(issue, agent) do
            :ok ->
              checkout_and_start(issue, agent, required_role, state, goal_allowances)

            {:error, {:runtime_admission_deferred, _reason}} ->
              # Known local capacity / admission deferred at preflight time:
              # defer without retry churn or backoff increment.
              {state, goal_allowances}

            {:error, reason} ->
              Logger.warning(
                "[Dispatcher] Runtime preflight blocked issue #{issue.id}: #{inspect(reason)}"
              )

              {record_dispatch_failure(issue, state, {:preflight_failed, reason}),
               goal_allowances}
          end

        {:error, :no_agent_available} ->
          Logger.info("[Dispatcher] No eligible agent available for issue #{issue.id}")
          {record_dispatch_failure(issue, state, :no_agent), goal_allowances}
      end
    end
  end

  defp checkout_and_start(issue, agent, required_role, %State{} = state, goal_allowances) do
    # Checkout is the admission boundary (spec 5.5): recheck and bind under
    # Company -> optional GoalRun -> Agent -> Issue locks, then commit BEFORE
    # Orchestrator.start_and_run/2,3 so init/1 does not wait on these checkout locks.
    case admit_and_checkout(issue, agent, required_role, goal_allowances) do
      {:ok, checked_out} ->
        start_result =
          case state.runtime_admission_server do
            nil ->
              Orchestrator.start_and_run(checked_out, agent.id)

            server ->
              Orchestrator.start_and_run(checked_out, agent.id, runtime_admission_server: server)
          end

        case start_result do
          {:ok, pid} ->
            # Monitor the orchestrator so a brutal kill (which skips
            # terminate/2 and therefore never sends :session_ended) still
            # frees the concurrency slot and releases the issue.
            ref = Process.monitor(pid)
            Cympho.Telemetry.dispatch_started(checked_out, agent.id, required_role)
            # Bind stamp: roster last_heartbeat_at must advance on real
            # dispatch, not only on PATCH status.
            _ = Agents.touch_heartbeat(agent)

            execution_class = execution_class_for_agent(agent)

            next_state = %{
              state
              | running_issue_ids: MapSet.put(state.running_issue_ids, issue.id),
                running_classes: Map.put(state.running_classes, issue.id, execution_class),
                retry_attempts: Map.delete(state.retry_attempts, issue.id),
                monitors: Map.put(state.monitors, ref, issue.id)
            }

            {next_state, decrement_goal_allowance(goal_allowances, issue.goal_id)}

          {:error, reason} ->
            Logger.warning(
              "[Dispatcher] Failed to start orchestrator for issue #{issue.id}: #{inspect(reason)}"
            )

            # Undo only the checkout snapshot we started from. Orchestrator
            # creation can lose a checkout_run_id bind race after another run
            # has become the legitimate owner; unconditional release here
            # would clear that successor's lock and double-dispatch the issue.
            _ = Issues.release_unbound_checkout(checked_out, :todo)

            {record_dispatch_failure(issue, state, :orchestrator_start_failed), goal_allowances}
        end

      {:skip, _reason} ->
        # Admission refusal: skip quietly without checkout, start or retry strike.
        {state, goal_allowances}

      {:error, :already_assigned} ->
        Logger.info(
          "[Dispatcher] Issue #{issue.id} already assigned by another process (race condition handled)"
        )

        {state, goal_allowances}

      {:error, reason} ->
        Logger.warning("[Dispatcher] Failed to checkout issue #{issue.id}: #{inspect(reason)}")

        {record_dispatch_failure(issue, state, :checkout_failed), goal_allowances}
    end
  end

  defp goal_run_allowances(ready_candidates) do
    pairs =
      Enum.reduce(ready_candidates, MapSet.new(), fn
        %Issue{company_id: company_id, goal_id: goal_id}, acc
        when is_binary(company_id) and is_binary(goal_id) ->
          MapSet.put(acc, {company_id, goal_id})

        _issue, acc ->
          acc
      end)

    Enum.reduce(pairs, %{}, fn {company_id, goal_id}, acc ->
      case newest_goal_run(company_id, goal_id) do
        %GoalRun{status: :running} = run ->
          consumed = goal_consumed_runs(run.company_id, run.goal_id, run.started_at)
          Map.put(acc, run.goal_id, max(0, run.max_runs - consumed))

        _ ->
          acc
      end
    end)
  end

  defp goal_run_exhausted?(%Issue{goal_id: goal_id}, goal_allowances) when is_binary(goal_id) do
    case Map.fetch(goal_allowances, goal_id) do
      {:ok, remaining} -> remaining <= 0
      :error -> false
    end
  end

  defp goal_run_exhausted?(_issue, _goal_allowances), do: false

  # D116: the running run's planning task runs only for the CEO GoalRuns.ceo/1 selects.
  # Any other holder, or none, is skipped quietly: no preflight, checkout or retry strike.
  # BacklogPlanner's next planning pass returns it to that CEO (reset_run_planning_issue/2);
  # its wake cooldown can delay that pass.
  defp planning_held_by_other?(
         %Issue{origin_type: "backlog_planner", id: id, assignee_id: assignee_id} = issue
       ) do
    case GoalRuns.running_run(issue.company_id) do
      %GoalRun{planning_issue_id: ^id} ->
        not match?({:ok, %Agent{id: ^assignee_id}}, GoalRuns.ceo(issue.company_id))

      _ ->
        false
    end
  end

  defp planning_held_by_other?(_issue), do: false

  defp decrement_goal_allowance(goal_allowances, goal_id) when is_binary(goal_id) do
    if Map.has_key?(goal_allowances, goal_id) do
      Map.update!(goal_allowances, goal_id, &max(&1 - 1, 0))
    else
      goal_allowances
    end
  end

  defp decrement_goal_allowance(goal_allowances, _goal_id), do: goal_allowances

  defp admit_and_checkout(
         %Issue{company_id: company_id, goal_id: goal_id} = candidate,
         agent,
         required_role,
         goal_allowances
       )
       when is_binary(company_id) do
    result =
      Cympho.Repo.transaction(fn ->
        # FOR UPDATE blocks every insert referencing the company and can deadlock
        # with an issue-lock holder inserting such a row; keep the mutex weaker.
        case Cympho.Repo.one(
               from c in Company,
                 where: c.id == ^company_id,
                 lock: "FOR NO KEY UPDATE"
             ) do
          nil ->
            {:skip, :company_missing}

          _company ->
            newest_run =
              if is_binary(goal_id),
                do: newest_goal_run(company_id, goal_id, lock?: true),
                else: nil

            case Cympho.Repo.one(
                   from a in Agent,
                     where: a.id == ^agent.id,
                     lock: "FOR UPDATE"
                 ) do
              nil ->
                {:skip, :agent_missing}

              %Agent{status: :terminated} ->
                {:skip, :agent_terminated}

              %Agent{governance_status: "terminated"} ->
                {:skip, :agent_terminated}

              %Agent{} ->
                case Cympho.Repo.one(
                       from i in Issue,
                         where: i.id == ^candidate.id,
                         lock: "FOR UPDATE NOWAIT"
                     ) do
                  nil ->
                    {:skip, :issue_missing}

                  %Issue{company_id: ^company_id, goal_id: ^goal_id} = issue ->
                    if Repo.exists?(
                         from r in GoalRuns.ended_planning_issue_ids_query(),
                           where: r.planning_issue_id == ^issue.id
                       ) do
                      {:skip, :ended_planning_task}
                    else
                      case goal_run_checkout_eligibility(newest_run, goal_id, goal_allowances) do
                        :ok ->
                          {:checkout, Issues.checkout_issue(candidate, agent, required_role)}

                        {:skip, _reason} = skip ->
                          skip
                      end
                    end

                  %Issue{} ->
                    {:skip, :goal_changed}
                end
            end
        end
      end)

    case result do
      {:ok, {:checkout, checkout_result}} -> checkout_result
      {:ok, {:skip, _reason} = skip} -> skip
      {:error, reason} -> {:error, reason}
    end
  rescue
    # D116: a busy issue is a quiet retry on a later poll, not a missing issue or a strike.
    # Only this final Issue lock is NOWAIT; the Company wait stays unbounded (D69).
    error in Postgrex.Error ->
      case error.postgres do
        %{code: :lock_not_available} -> {:skip, :issue_busy}
        _ -> reraise error, __STACKTRACE__
      end
  end

  defp admit_and_checkout(issue, agent, required_role, _goal_allowances) do
    Issues.checkout_issue(issue, agent, required_role)
  end

  defp newest_goal_run(company_id, goal_id, opts \\ []) do
    base =
      from r in GoalRun,
        where: r.company_id == ^company_id and r.goal_id == ^goal_id,
        order_by: [desc: r.started_at, desc: r.inserted_at],
        limit: 1

    query =
      if Keyword.get(opts, :lock?, false),
        do: lock(base, "FOR UPDATE"),
        else: base

    Cympho.Repo.one(query)
  end

  defp goal_consumed_runs(company_id, goal_id, since) do
    Cympho.Repo.one!(
      from hr in Run,
        join: i in Issue,
        on: i.id == hr.issue_id,
        where:
          hr.company_id == ^company_id and i.company_id == ^company_id and i.goal_id == ^goal_id,
        where:
          (not is_nil(hr.started_at) and hr.started_at >= ^since) or
            (hr.status == "pending" and is_nil(hr.started_at)),
        select: count(hr.id)
    )
  end

  defp goal_spend_since(company_id, goal_id, since) do
    Cympho.Repo.one!(
      from tu in TokenUsage,
        where:
          tu.company_id == ^company_id and tu.goal_id == ^goal_id and tu.inserted_at >= ^since,
        select: sum(tu.cost_usd)
    ) || Decimal.new("0")
  end

  defp goal_run_checkout_eligibility(nil, _goal_id, _goal_allowances), do: :ok

  defp goal_run_checkout_eligibility(
         %GoalRun{status: :ended, acknowledged_at: acknowledged_at},
         _goal_id,
         _goal_allowances
       )
       when not is_nil(acknowledged_at),
       do: :ok

  defp goal_run_checkout_eligibility(%GoalRun{status: :paused}, _goal_id, _goal_allowances),
    do: {:skip, :goal_run_closed}

  defp goal_run_checkout_eligibility(%GoalRun{status: :ended}, _goal_id, _goal_allowances),
    do: {:skip, :goal_run_closed}

  defp goal_run_checkout_eligibility(%GoalRun{status: :running} = run, goal_id, goal_allowances) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    db_remaining =
      max(0, run.max_runs - goal_consumed_runs(run.company_id, run.goal_id, run.started_at))

    effective_remaining =
      case Map.fetch(goal_allowances, goal_id) do
        {:ok, poll_remaining} -> min(db_remaining, poll_remaining)
        :error -> db_remaining
      end

    cond do
      DateTime.compare(run.stop_on, now) != :gt ->
        {:skip, :deadline}

      not Decimal.lt?(
        goal_spend_since(run.company_id, run.goal_id, run.started_at),
        run.spend_limit_usd
      ) ->
        {:skip, :spend_limit}

      effective_remaining <= 0 ->
        {:skip, :run_limit}

      true ->
        :ok
    end
  end

  # If an issue carries `assigned_role` it was placed there by a handoff or
  # submit_review and should have been woken via the WakeupQueue. By the time
  # the dispatcher poll picks it up, more than `@stalled_wakeup_threshold_ms`
  # since `updated_at` means the wake never fired (or fired and was lost).
  # Emit a telemetry event so operators can alert on it.
  defp maybe_emit_stalled_wakeup(%Cympho.Issues.Issue{
         assigned_role: role,
         status: :todo,
         updated_at: updated_at,
         id: issue_id,
         company_id: company_id
       })
       when not is_nil(role) and not is_nil(updated_at) do
    age_ms = DateTime.diff(DateTime.utc_now(), updated_at, :millisecond)

    if age_ms >= @stalled_wakeup_threshold_ms do
      :telemetry.execute(
        [:cympho, :dispatcher, :stalled_wakeup],
        %{age_ms: age_ms},
        %{issue_id: issue_id, company_id: company_id, role: role}
      )

      Logger.warning(
        "[Dispatcher] stalled wakeup: issue=#{issue_id} role=#{inspect(role)} age_ms=#{age_ms}"
      )
    end

    :ok
  end

  defp maybe_emit_stalled_wakeup(_issue), do: :ok

  @doc false
  # Public for testing — bounded exponential backoff for the retry scheduler.
  def backoff_ms_for_attempt(attempts) when attempts >= 0 do
    min(round(@base_backoff_ms * :math.pow(2, attempts)), @max_backoff_ms)
  end

  @doc """
  Resolves the agent the dispatcher would use for an issue without checking it out.

  This is read-only and mirrors the dispatch path's explicit-assignee and
  fallback-chain routing rules so operator previews do not drift from runtime
  behavior.
  """
  @spec preview_agent_for_issue(Cympho.Issues.Issue.t()) ::
          {:ok, Cympho.Agents.Agent.t()} | {:error, :no_agent_available}
  def preview_agent_for_issue(%Cympho.Issues.Issue{} = issue),
    do: agent_for_issue(issue, false)

  @doc false
  # Public for testing — retry bookkeeping for failed dispatches.
  def record_dispatch_failure(%Cympho.Issues.Issue{} = issue, %State{} = state, reason) do
    # When the fallback chain has nothing to assign — every role from the
    # issue's primary role through every fallback is empty or busy — wake
    # the CEO so they can decide between hiring a new agent (`spawn_agent`),
    # re-decomposing the issue, or cancelling. Without this signal, the
    # dispatcher silently backs off for up to 10 minutes.
    if reason == :no_agent do
      escalate_no_agent_for_role(issue)
    end

    current_entry = state.retry_attempts[issue.id]
    attempts = if current_entry, do: current_entry.attempts, else: 0

    # Attempts past @max_retries keep retrying at the max backoff interval
    # rather than giving up: permanently abandoning a :todo issue would be a
    # silent stuck state, while the old "stop tracking" behavior actually
    # retried on EVERY poll with an error log each time. Cap the counter so
    # the backoff math stays bounded.
    next_attempts = min(attempts + 1, @max_retries)
    backoff_ms = backoff_ms_for_attempt(attempts)
    next_retry_at = :os.system_time(:millisecond) + backoff_ms

    Cympho.Telemetry.dispatch_retry_scheduled(issue, next_attempts, backoff_ms)

    new_retry_entry = %{attempts: next_attempts, next_retry_at: next_retry_at}
    new_retries = Map.put(state.retry_attempts, issue.id, new_retry_entry)

    Logger.info(
      "[Dispatcher] Scheduling retry #{next_attempts}/#{@max_retries} for issue #{issue.id} in #{backoff_ms}ms (reason: #{inspect(reason)})"
    )

    %{state | retry_attempts: new_retries}
  end

  # Best-effort escalation. If the company has no staffing owner this no-ops;
  # the issue will continue to back off and will be retried when the next agent
  # goes idle (which won't help, but at least nothing crashes).
  defp escalate_no_agent_for_role(%Cympho.Issues.Issue{company_id: nil}), do: :ok

  defp escalate_no_agent_for_role(
         %Cympho.Issues.Issue{id: issue_id, company_id: company_id, assigned_role: role} =
           issue
       ) do
    run = GoalRuns.running_run(company_id)

    # During a running run the recipient and the wake's role follow the inferred
    # role, as the hire check does: a task with no role written on it must still
    # reach the CTO for a delivery role. With no running run nothing changes.
    role = if run, do: Router.infer_role(issue), else: role

    owner =
      case run do
        nil ->
          staffing_owner(company_id, role)

        _run ->
          if goal_run_hire_wanted?(issue), do: goal_run_staffing_owner(company_id, role)
      end

    case owner do
      {:ok, %Cympho.Agents.Agent{id: owner_id}} ->
        # Coalesce: don't spam if a recent no_agent_for_role already exists
        # for this issue. The wake queue dedups on agent+issue+reason, so
        # this is more of a logging guard than a correctness one.
        _ =
          Cympho.Wakes.wake_for_no_agent_for_role(owner_id, issue_id, %{
            "company_id" => company_id,
            "missing_role" => role && to_string(role)
          })

        :ok

      _ ->
        :ok
    end
  rescue
    e ->
      Logger.warning(
        "[Dispatcher] no_agent escalation failed for issue #{issue_id}: #{Exception.message(e)}"
      )

      :ok
  end

  # Called only on the running-run branch, for goal and non-goal work alike.
  # A hire is asked for only when the task is unassigned and nobody holds its
  # inferred role. Paused permanent staff count; temporary workers do not (spec 5.7).
  defp goal_run_hire_wanted?(%Issue{company_id: company_id} = issue) do
    is_nil(issue.assignee_id) and
      not goal_run_role_staffed?(company_id, Router.infer_role(issue))
  end

  defp goal_run_role_staffed?(company_id, role) do
    company_id
    |> Agents.list_agents_by_company()
    |> Enum.any?(fn a ->
      a.role == role and a.status != :terminated and a.governance_status != "terminated"
    end)
  end

  defp goal_run_staffing_owner(company_id, role) do
    cto =
      if Agent.normalize_role(role) in @cto_staffed_roles do
        Cympho.Repo.one(
          from a in Agent,
            where:
              a.company_id == ^company_id and a.role == :cto and
                a.status not in [:terminated, :pending_approval] and
                a.governance_status not in ["terminated", "pending_approval"],
            order_by: [asc: a.inserted_at, asc: a.id],
            limit: 1
        )
      end

    case cto do
      %Agent{} -> {:ok, cto}
      nil -> GoalRuns.ceo(company_id)
    end
  end

  # Engineering staffing belongs to the CTO, who outranks every delivery role
  # and can hire them directly. Routing every gap to the CEO cost a turn and an
  # extra hop, and left the CTO holding a plan it could not staff. Falls back to
  # the CEO when the company has no CTO.
  defp staffing_owner(company_id, role) do
    with true <- Cympho.Agents.Agent.normalize_role(role) in @cto_staffed_roles,
         {:ok, cto} <- Cympho.Agents.get_company_cto(company_id) do
      {:ok, cto}
    else
      _ -> Cympho.Agents.get_company_ceo(company_id)
    end
  end

  defp agent_for_issue(issue, recover_errors? \\ true)

  defp agent_for_issue(%Cympho.Issues.Issue{} = issue, recover_errors?) do
    case assigned_agent_for_issue(issue, recover_errors?) do
      {:ok, agent} ->
        {:ok, agent}

      :unassigned ->
        routed_agent_for_issue(issue, recover_errors?)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp assigned_agent_for_issue(%Cympho.Issues.Issue{assignee_id: nil}, _recover_errors?),
    do: :unassigned

  defp assigned_agent_for_issue(%Cympho.Issues.Issue{} = issue, recover_errors?) do
    case Agents.get_agent(issue.assignee_id) do
      {:ok, %Agent{} = agent} ->
        case maybe_recover_error_agent(agent, recover_errors?) do
          {:ok, agent} ->
            evaluate_assigned_agent(issue, agent)

          {:error, _} ->
            {:error, :no_agent_available}
        end

      {:error, _} ->
        {:error, :no_agent_available}
    end
  end

  # Transient :error must self-heal under the dispatcher path — AgentHeartbeat
  # skips do_heartbeat (and maybe_recover_error_status) when
  # delegate_to_dispatcher is true (the default).
  defp maybe_recover_error_agent(%Agent{status: :error} = agent, false),
    do: {:ok, %{agent | status: :idle}}

  defp maybe_recover_error_agent(%Agent{status: :error} = agent, true) do
    Logger.info("[Dispatcher] recovering agent from error status",
      agent_id: agent.id,
      company_id: agent.company_id,
      component: "dispatcher"
    )

    Agents.recover_error_status(agent)
  end

  defp maybe_recover_error_agent(%Agent{} = agent, _recover_errors?), do: {:ok, agent}

  defp evaluate_assigned_agent(%Cympho.Issues.Issue{} = issue, %Agent{} = agent) do
    required_role = Router.infer_role(issue)

    cond do
      agent.status != :idle ->
        {:error, :no_agent_available}

      # `list_eligible_agents/2` filters governance on the routed path; the
      # explicit-assignee path bypassed it entirely. Since governance
      # termination/pause leaves `status` untouched, a stopped agent kept
      # receiving every issue already pinned to it — which is exactly what a
      # manager's `delegate` produces.
      not Agents.governance_active?(agent) ->
        Logger.info("[Dispatcher] assignee blocked by governance",
          agent_id: agent.id,
          issue_id: issue.id,
          company_id: issue.company_id,
          status: agent.governance_status,
          component: "dispatcher"
        )

        {:error, :no_agent_available}

      Agents.is_agent_at_capacity?(agent) ->
        {:error, :no_agent_available}

      not same_company?(issue, agent) ->
        {:error, :no_agent_available}

      not Cympho.Issues.Issue.role_authorized?(agent.role, required_role) ->
        {:error, :no_agent_available}

      true ->
        {:ok, agent}
    end
  end

  defp routed_agent_for_issue(%Cympho.Issues.Issue{} = issue, recover_errors?) do
    primary_role = Router.infer_role(issue)
    fallback_roles = Router.fallback_chain(primary_role)
    all_roles = [primary_role | fallback_roles]

    # Fail-closed: never fall back to an unscoped agent list when company_id is nil.
    case issue.company_id do
      company_id when is_binary(company_id) ->
        Enum.each(all_roles, fn role ->
          eligible =
            Agents.list_eligible_agents(role, company_id, recover_errors?: recover_errors?)

          case Router.select_agent(role, eligible) do
            {:ok, agent} -> throw({:found, agent})
            {:error, _} -> :continue
          end
        end)

        {:error, :no_agent_available}

      _ ->
        {:error, :no_agent_available}
    end
  catch
    {:found, agent} -> {:ok, agent}
  end

  # Fail-closed: both sides must share a non-nil company_id.
  defp same_company?(
         %Cympho.Issues.Issue{company_id: company_id},
         %Agent{company_id: company_id}
       )
       when is_binary(company_id) and company_id != "",
       do: true

  defp same_company?(_issue, _agent), do: false
end
