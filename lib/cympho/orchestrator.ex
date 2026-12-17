defmodule Cympho.Orchestrator do
  @moduledoc """
  Represents an active agent session for an issue.

  Receives AgentRunner Port messages and translates them into session lifecycle events,
  publishing results via PubSub for LiveView consumption.

  Session lifecycle:
    start_session -> session_started -> tool_call_detected (possibly multiple) -> turn_completed -> session_ended

  Each orchestrator instance is registered by issue_id and manages
  a single agent session, forwarding messages to the caller via messages
  from AgentRunner.

  Protocol:
    - Started by AgentHeartbeat via `start_and_run/2`
    - Calls AgentRunner.run/4 with self() as recipient_pid
    - Receives {:session_started, session_id}, {:tool_call_detected, session_id, tool_call},
      {:turn_completed, session_id, result}, {:turn_ended_with_error, session_id, reason} from AgentRunner
    - On completion: creates Comment, transitions issue, updates agent status
  """

  @enforce_keys [:issue, :agent_id]
  defstruct [
    :issue,
    :agent_id,
    :session_id,
    :run_id,
    :runtime_context,
    :runtime_admission_token,
    :runtime_admission_class,
    :heartbeat_timer,
    :heartbeat_token,
    :status,
    :fallback_profile_ids,
    no_work_retry_count: 0,
    turn_count: 0,
    tool_traces: %{},
    completed_call_ids: MapSet.new(),
    fallback_errors: [],
    adapter_session_seen?: false,
    adapter_session_misses: 0,
    opts: []
  ]

  use GenServer
  require Logger

  import Ecto.Query, only: [from: 2]

  alias Cympho.{
    Adapters.Error,
    Issues,
    Comments,
    Agents,
    Activities,
    HeartbeatEngine,
    Adapters,
    AgentActions,
    IssueDigest,
    ReviewNudges,
    Runtime,
    WorkProducts,
    AuditTrail.Instrumenter
  }

  alias Cympho.Adapters.Adapter
  alias Cympho.RuntimeAdmission
  alias Cympho.Secrets.Redaction

  alias Cympho.Issues.Issue

  @heartbeat_tick_interval 30_000
  @adapter_cleanup_timeout_ms Application.compile_env(
                                :cympho,
                                :adapter_cleanup_timeout_ms,
                                2_000
                              )
  # Consecutive heartbeat ticks (30s apart) the adapter session may be
  # missing from AdapterSessions after having been seen, before we treat
  # the worker as dead. Two ticks tolerates a race with late registration
  # or a brief re-register between retries.
  @adapter_session_liveness_misses 2
  # How long a caller waits for an orchestrator to shut down before killing it.
  # Short enough that a company stop with several wedged sessions still fits
  # inside the Dispatcher's own 15s call budget.
  @stop_timeout 5_000
  @adapter_failure_circuit_breaker_threshold 3
  @no_progress_circuit_breaker_threshold 3
  # Hands-off goal runs (spec 5.7): failed agent runs in a row, none a
  # provider failure, after which a goal task is blocked instead of released.
  @goal_run_failed_runs_to_block 4
  @completion_contract_blocker_keys MapSet.new([
                                      :agent_note,
                                      :owner_summary,
                                      :work_product,
                                      :delivery_comment,
                                      :review_decision,
                                      :ceo_owner_update,
                                      :code_reference
                                    ])

  @registry Cympho.OrchestratorRegistry
  @max_no_work_retries 1

  ## Client API

  @doc """
  Starts an orchestrator for the given issue and agent, runs the session immediately.
  Returns {:ok, pid} or {:error, reason}.
  """
  @spec start_and_run(map(), String.t()) :: {:ok, pid()} | {:error, atom()}
  def start_and_run(%{id: issue_id} = issue, agent_id, opts \\ []) when is_binary(agent_id) do
    # A web-only release (config/prod.exs) runs no agents, whoever asks.
    if Application.get_env(:cympho, :web_only?) == true,
      do: {:error, :web_only},
      else: do_start_and_run(issue_id, issue, agent_id, opts)
  end

  defp do_start_and_run(issue_id, issue, agent_id, opts) do
    # `GenServer.start/3` with a `:name` is itself the atomic gate via the
    # Registry — a redundant `Registry.lookup` before it creates a TOCTOU window
    # where a concurrent caller can win and we incorrectly report a permanent
    # `:already_started` (which the dispatcher then treats as a dispatch failure
    # and retries with backoff).
    #
    # Intentionally NOT linked to the caller: sessions are started by the
    # dispatcher, agent heartbeats, and LiveViews, and must survive any of
    # them going away (a closed browser tab must not abort an agent run, and
    # an orchestrator crash must not take down its caller). The dispatcher
    # monitors the returned pid for slot cleanup; the watchdog and boot-time
    # orphan recovery cover brutal kills.
    name = via_tuple(issue_id)

    case GenServer.start(__MODULE__, {issue, agent_id, opts}, name: name) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        # Existing orchestrator is fine — caller can attach to it.
        {:ok, pid}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Looks up the orchestrator PID for a given issue.
  """
  @spec whereis(String.t()) :: pid() | nil
  def whereis(issue_id) do
    case Registry.lookup(@registry, issue_id) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @doc """
  Subscribes to orchestrator events for a given issue.
  """
  def subscribe(issue_id) do
    Phoenix.PubSub.subscribe(Cympho.PubSub, "orchestrator:#{issue_id}")
  end

  @doc """
  Stops the orchestrator for a given issue.
  """
  @spec stop(String.t(), term()) :: :ok
  def stop(issue_id, reason \\ :normal) do
    case whereis(issue_id) do
      nil ->
        :ok

      pid when pid == self() ->
        send(self(), {:stop_orchestrator, reason})
        :ok

      pid ->
        stop_with_deadline(pid, reason)
    end
  end

  @doc "Stops only the exact orchestrator process still owning an agent run."
  def stop_owned(pid, agent_id, run_id, reason) when is_pid(pid) do
    monitor = Process.monitor(pid)

    try do
      case GenServer.call(pid, {:stop_if_owner, agent_id, run_id, reason}, @stop_timeout) do
        :ok ->
          receive do
            {:DOWN, ^monitor, :process, ^pid, _} ->
              case Cympho.AdapterSessions.owners_for_controller(pid) do
                {:ok, []} -> :ok
                _ -> {:error, :cleanup_pending}
              end
          after
            @stop_timeout ->
              Process.exit(pid, :kill)

              receive do
                {:DOWN, ^monitor, :process, ^pid, _} -> :ok
              after
                @adapter_cleanup_timeout_ms -> :ok
              end

              {:error, :cleanup_pending}
          end

        error ->
          error
      end
    catch
      :exit, _ -> {:error, :not_running}
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  # `GenServer.stop/2` waits `:infinity`. This is called from the single global
  # Dispatcher during a company stop, so one orchestrator wedged in
  # `terminate/2` — an adapter that will not cancel, a slow provider release —
  # blocked all dispatch permanently. Bound the wait, then take the slot back
  # by force: an operator asking a company to stop has to get it.
  defp stop_with_deadline(pid, reason) do
    GenServer.stop(pid, reason, @stop_timeout)
  catch
    :exit, _ ->
      Logger.warning("orchestrator did not stop within its deadline; killing it",
        component: "orchestrator",
        reason: inspect(reason)
      )

      Process.exit(pid, :kill)
      :ok
  end

  @doc """
  Gets the current session state for a given issue.
  Returns nil if no orchestrator is running for the issue.
  """
  @spec get_session_state(String.t()) :: map() | nil
  def get_session_state(issue_id) do
    case whereis(issue_id) do
      nil ->
        nil

      pid ->
        try do
          GenServer.call(pid, :get_session_state, 5000)
        catch
          :exit, _ -> nil
        end
    end
  end

  defp via_tuple(issue_id) do
    {:via, Registry, {@registry, issue_id}}
  end

  # The checkout preloads every comment on the task, and this process can live for an
  # hour, so the session does not keep them. The prompt loads comments by query; its
  # two owner-feedback lookups use the preloaded list only as a fallback when their
  # own query returns nothing.
  defp without_comments(%Issue{} = issue), do: Ecto.reset_fields(issue, [:comments])
  defp without_comments(issue), do: issue

  @impl true
  def init({issue, agent_id, opts}) do
    session = %__MODULE__{issue: without_comments(issue), agent_id: agent_id, opts: opts}

    case create_pending_run(session, issue, agent_id) do
      {:ok, session} -> {:ok, session, {:continue, :start_session}}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:start_session, %__MODULE__{} = session) do
    case prepare_runtime(session) do
      {:ok, module, config, runtime_context} ->
        case start_runtime_session(session, module, config, runtime_context) do
          {:ok, started_session} -> {:noreply, started_session}
          {:error, reason} -> stop_before_adapter_dispatch(session, reason)
        end

      {:error, error} ->
        handle_preflight_or_resolution_error(session, error)
    end
  rescue
    exception ->
      # A crash while preparing the runtime must not strand the issue in
      # :in_progress with no follow-up — fail the run, leave an operator
      # comment, and park the issue instead of crash-looping every poll.
      Logger.error("[Orchestrator] runtime preparation crashed",
        issue_id: session.issue.id,
        agent_id: session.agent_id,
        error: Exception.message(exception)
      )

      handle_preflight_error(session, {:preflight_crashed, Exception.message(exception)})
  end

  # Stale adapter-session messages. After a provider fallback or no-work
  # retry the previous worker is gone, but a late message from it (or from
  # the liveness prod racing a real terminal message) must not be processed
  # as if it belonged to the current attempt — that would double-finalize
  # the run or trigger a second fallback.
  @impl true
  def handle_info({event, msg_session_id, _payload}, %__MODULE__{session_id: current} = session)
      when event in [
             :tool_call_detected,
             :tool_call_completed,
             :turn_completed,
             :turn_ended_with_error
           ] and
             not is_nil(current) and msg_session_id != current do
    Logger.warning("[Orchestrator] Ignoring message from stale adapter session",
      issue_id: session.issue.id,
      agent_id: session.agent_id,
      event: event
    )

    {:noreply, session}
  end

  def handle_info(
        {:turn_ended_with_error, msg_session_id, reason, _usage},
        %__MODULE__{session_id: current} = session
      )
      when not is_nil(current) and msg_session_id != current,
      do: handle_info({:turn_ended_with_error, msg_session_id, reason}, session)

  @impl true
  def handle_info({:session_started, session_id}, %__MODULE__{session_id: current} = session)
      when not is_nil(current) and session_id != current do
    {:noreply, session}
  end

  def handle_info({:session_started, session_id}, %__MODULE__{} = session) do
    _ = Instrumenter.record_session_event(session, "started")
    {:noreply, %{session | session_id: session_id}}
  end

  @impl true
  def handle_info({:turn_progress, _session_id, progress}, %__MODULE__{} = session) do
    # The moduledoc has always advertised publishing to `orchestrator:<issue_id>`
    # for LiveView, but nothing ever broadcast there — the only test of
    # `subscribe/1` broadcast to itself, so it passed without a publisher
    # existing. This is that publisher: it is what an owner sees between
    # "running" and a finished comment.
    CymphoWeb.Events.broadcast_run_progress(session.issue, session.run_id, progress)

    {:noreply, session}
  end

  @impl true
  def handle_info({:tool_call_detected, _session_id, tool_call}, %__MODULE__{} = session) do
    issue = session.issue
    agent_id = session.agent_id

    {updated_tool_traces, _trace_id} =
      capture_tool_call(tool_call, issue, agent_id, session.tool_traces, session.run_id)

    # Record tool call (args/results redacted — never re-emit raw payloads)
    _ =
      Instrumenter.record_tool_call(
        session,
        tool_call["name"],
        tool_call["input"] || %{},
        "[in_progress]"
      )

    {:noreply, %{session | turn_count: session.turn_count + 1, tool_traces: updated_tool_traces}}
  end

  @impl true
  def handle_info({:tool_call_completed, _session_id, tool_call}, %__MODULE__{} = session)
      when is_map(tool_call) do
    call_id = tool_call["id"]

    if MapSet.member?(session.completed_call_ids, call_id) do
      {:noreply, session}
    else
      arguments =
        (tool_call["input"] || %{})
        |> Map.put("_native_call_id", call_id)
        |> Map.put("_native_run_id", session.run_id)

      {_tool_traces, _trace_id} =
        capture_tool_call(tool_call, session.issue, session.agent_id, %{}, session.run_id, %{
          status: tool_call["status"],
          tool_result: blank_to_nil(tool_call["result"]),
          tool_arguments: arguments,
          occurred_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      _ =
        Instrumenter.record_tool_call(
          session,
          tool_call["name"],
          tool_call["input"] || %{},
          tool_call["result"] || ""
        )

      {:noreply,
       %{
         session
         | turn_count: session.turn_count + 1,
           completed_call_ids: MapSet.put(session.completed_call_ids, call_id)
       }}
    end
  end

  @impl true
  def handle_info({:turn_completed, _session_id, result}, %__MODULE__{} = session) do
    session = release_after_adapter_exit(session)
    issue = session.issue
    agent_id = session.agent_id

    # Process tool results from the response
    updated_tool_traces = process_tool_results(result, session.tool_traces)

    # Record session completion
    _ =
      Instrumenter.record_session_event(session, "completed", %{
        "turn_count" => session.turn_count + 1
      })

    body = extract_result_content(result)

    create_agent_comment(issue, agent_id, body)

    action_result =
      run_turn_actions_and_finalize(
        %{session | tool_traces: updated_tool_traces},
        issue,
        agent_id,
        body,
        result
      )

    maybe_queue_completion_contract_nudge(issue, agent_id, action_result)

    case action_result do
      :ok ->
        Activities.log_heartbeat_event(issue.id, :completed, %{
          agent_id: agent_id,
          turn_count: session.turn_count + 1
        })

      {:error, reason} ->
        Activities.log_heartbeat_event(issue.id, :failed, %{
          agent_id: agent_id,
          turn_count: session.turn_count + 1,
          reason: inspect(reason)
        })
    end

    finalize_agent_after_completed_turn(issue, agent_id, action_result)
    reset_adapter_failure(agent_id)

    {:stop, :normal, session}
  rescue
    exception ->
      # An exception while processing a completed turn must still end in a
      # terminal outcome: fail the run, park the issue with an operator
      # comment, and free the agent — never crash and strand the issue.
      Logger.error("[Orchestrator] crashed while processing completed turn",
        issue_id: session.issue.id,
        agent_id: session.agent_id,
        error: Exception.message(exception)
      )

      fail_engine_run(
        session,
        {:turn_processing_crashed, Exception.message(exception)},
        safe_run_attrs(result)
      )

      message =
        "Cympho crashed while processing the agent's response (#{Exception.message(exception)})."

      # Only block if the crash left the issue mid-flight. If the agent's
      # actions already resolved it (handoff, review, done) before the
      # crash, blocking would undo legitimate progress.
      case Issues.get_issue(session.issue.id) do
        {:ok, %Issue{status: :in_progress} = latest} ->
          block_issue_with_comment(latest, message <> " Issue blocked for operator review.")

        _ ->
          create_system_comment(session.issue, message)
      end

      set_agent_idle(session.agent_id)
      {:stop, :normal, session}
  end

  @impl true
  def handle_info({:turn_ended_with_error, session_id, reason}, %__MODULE__{} = session),
    do: handle_info({:turn_ended_with_error, session_id, reason, nil}, session)

  # Adapters attach the usage a failed turn still billed as a fourth element.
  def handle_info({:turn_ended_with_error, _session_id, reason, usage}, %__MODULE__{} = session) do
    # Adapter failure reasons can carry raw CLI output or provider error
    # bodies. Strip this run's secrets before the reason is logged, persisted
    # on the run or traces, or put in a comment.
    reason =
      reason
      |> Redaction.redact_term(Redaction.runtime_secrets(session.runtime_context))
      |> normalize_result_error_provider(session_adapter_name(session))

    session = release_after_adapter_exit(session)
    issue = session.issue
    agent_id = session.agent_id

    Logger.warning("[Orchestrator] Session ended with error",
      issue_id: issue.id,
      agent_id: agent_id,
      company_id: issue.company_id,
      reason: inspect(reason)
    )

    # Mark pending tool traces as errored/timed out
    mark_pending_traces_as_errored(session.tool_traces, reason)

    fail_engine_run(session, reason, if(is_map(usage), do: extract_run_attrs(usage), else: %{}))

    if session.runtime_admission_token do
      # A terminal adapter message may arrive before its worker finishes
      # provider/Port cleanup. Never start a fallback under a second claim
      # while the first worker still owns node capacity.
      finish_failed_session(session, reason)
    else
      case native_overflow_or_fallback(session, reason) do
        {:native_overflow, overflow} ->
          stop_before_adapter_dispatch(session, overflow)

        {:ok, fallback_session} ->
          {:noreply, fallback_session}

        {:error, start_error} ->
          stop_before_adapter_dispatch(session, start_error)

        :none ->
          case maybe_start_no_work_retry(session, reason) do
            {:ok, retry_session} ->
              {:noreply, retry_session}

            {:error, start_error} ->
              stop_before_adapter_dispatch(session, start_error)

            :none ->
              if no_work_failure?(reason, session) do
                finish_retriable_no_work_session(session, reason)
              else
                finish_failed_session(session, reason)
              end
          end
      end
    end
  rescue
    exception ->
      # Retry/fallback plumbing must not crash the failure path — that
      # would skip blocking the issue and leave it stuck in :in_progress.
      Logger.error("[Orchestrator] crashed while handling session error",
        issue_id: session.issue.id,
        agent_id: session.agent_id,
        error: Exception.message(exception)
      )

      finish_failed_session(session, reason)
  end

  @impl true
  def handle_info({:heartbeat_tick, token}, %__MODULE__{heartbeat_token: token} = session)
      when is_reference(token) do
    session = %{session | heartbeat_timer: nil, heartbeat_token: nil}
    handle_heartbeat_tick(session, true)
  end

  def handle_info({:heartbeat_tick, _stale_token}, %__MODULE__{} = session),
    do: {:noreply, session}

  def handle_info(:heartbeat_tick, %__MODULE__{} = session),
    do: handle_heartbeat_tick(session, false)

  def handle_info({:stop_orchestrator_if_owner, agent_id, run_id, reason}, session) do
    if session.agent_id == agent_id and session.run_id == run_id do
      {:stop, reason, session}
    else
      {:noreply, session}
    end
  end

  def handle_info({:stop_orchestrator, reason}, session) do
    {:stop, reason, session}
  end

  def handle_info(msg, state) do
    issue_id =
      case state do
        %__MODULE__{issue: %{id: id}} -> id
        _ -> nil
      end

    Logger.warning(
      "[Orchestrator] Unexpected message (issue_id=#{inspect(issue_id)}): #{inspect(msg)}"
    )

    {:noreply, state}
  end

  defp run_turn_actions_and_finalize(session, issue, agent_id, body, result) do
    previous = Process.get(:cympho_goal_run_end_alerts, :absent)
    Process.put(:cympho_goal_run_end_alerts, [])

    try do
      action_result = handle_agent_actions(issue, agent_id, body, session.run_id)
      finalize_engine_run_for_action_result(session, result, action_result)
      Cympho.GoalRuns.flush_end_alerts()
      action_result
    catch
      kind, reason ->
        case Process.delete(:cympho_goal_run_end_alerts) do
          [_ | _] = abandoned_ids ->
            abandoned_ids
            |> Enum.reverse()
            |> Enum.uniq()
            |> Enum.each(fn run_id ->
              Logger.warning("GoalRuns: discarded queued end alerts on turn error",
                component: "goal_runs",
                company_id: issue.company_id,
                issue_id: issue.id,
                agent_id: agent_id,
                goal_run_id: run_id,
                error_kind: kind
              )
            end)

          _ ->
            :ok
        end

        :erlang.raise(kind, reason, __STACKTRACE__)
    after
      case previous do
        :absent -> Process.delete(:cympho_goal_run_end_alerts)
        ids -> Process.put(:cympho_goal_run_end_alerts, ids)
      end
    end
  end

  defp handle_heartbeat_tick(%__MODULE__{run_id: run_id} = session, timer_fired?)
       when run_id != nil do
    record_heartbeat(session)

    session =
      if timer_fired? or is_nil(session.heartbeat_timer),
        do: schedule_heartbeat_tick(session),
        else: session

    case check_company_status(session) do
      :ok ->
        check_adapter_session_liveness(session)

      {:stop, :company_paused} ->
        Logger.warning("[Orchestrator] Company paused during active session, stopping gracefully",
          component: "orchestrator",
          issue_id: session.issue.id
        )

        create_agent_comment(
          session.issue,
          session.agent_id,
          "Session stopped: company was paused. Cleanup waits for execution to stop " <>
            "and preserves newer ownership."
        )

        # A shutdown-shaped reason (unlike :normal) makes terminate/2 cancel
        # the live adapter session and attempt guarded run cancellation.
        {:stop, {:shutdown, :company_paused}, session}
    end
  end

  defp handle_heartbeat_tick(session, _timer_fired?), do: {:noreply, session}

  # The orchestrator records a run heartbeat on every tick, which masks the
  # run from the watchdog's stale detection — so a dead adapter worker (one
  # that crashed without sending a terminal message) would keep this session
  # alive forever. Adapters register their worker with AdapterSessions for
  # the lifetime of the run; once we have seen the session registered, its
  # sustained disappearance without a terminal message means the worker died.
  # Route that through the normal error path so retries/fallbacks/blocking
  # apply.
  defp check_adapter_session_liveness(%__MODULE__{session_id: nil} = session),
    do: {:noreply, session}

  defp check_adapter_session_liveness(%__MODULE__{} = session) do
    registered? = adapter_session_registered?(session.session_id)

    cond do
      registered? ->
        {:noreply, %{session | adapter_session_seen?: true, adapter_session_misses: 0}}

      not session.adapter_session_seen? ->
        # Never observed registered — adapters like agrenting/mock don't
        # register, so absence is not evidence of death.
        {:noreply, session}

      session.adapter_session_misses + 1 < @adapter_session_liveness_misses ->
        {:noreply, %{session | adapter_session_misses: session.adapter_session_misses + 1}}

      true ->
        Logger.warning("[Orchestrator] adapter worker disappeared without a terminal message",
          issue_id: session.issue.id,
          agent_id: session.agent_id,
          component: "orchestrator"
        )

        send(self(), {:turn_ended_with_error, session.session_id, :adapter_worker_died})
        {:noreply, session}
    end
  end

  defp adapter_session_registered?(session_id) do
    Cympho.AdapterSessions.registered?(session_id)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp finish_retriable_no_work_session(%__MODULE__{} = session, reason) do
    issue = session.issue
    agent_id = session.agent_id

    error_body = Error.comment(reason, adapter: session_adapter_name(session))
    create_agent_comment(issue, agent_id, error_body)

    case Issues.get_issue(issue.id) do
      {:ok, latest} ->
        if session_still_owns_failure_path?(latest, session) do
          disposition =
            cond do
              not goal_run_task?(latest) or not goal_run_failed_streak?(latest.id) ->
                {:release, latest}

              session_owns_exact_checkout?(latest, session) ->
                block_reason =
                  "Blocked after #{@goal_run_failed_runs_to_block} failed runs in a row " <>
                    "on this task. No retry was queued."

                goal_run_block_if_owned(session, latest, block_reason)

              true ->
                :ok
            end

          with {:release, owned} <- disposition do
            release_result =
              case Issues.clear_checkout_lock(owned, :todo) do
                {:ok, _} = ok ->
                  ok

                {:error, _} ->
                  Issues.update_issue(owned, %{
                    status: :todo,
                    checkout_run_id: nil,
                    checked_out_at: nil
                  })
              end

            case release_result do
              {:ok, released} ->
                create_agent_comment(
                  released,
                  agent_id,
                  "No usable adapter output released for redispatch. " <>
                    "Reason: #{format_no_work_reason(reason)}."
                )

                _ =
                  Cympho.Orchestrator.Dispatcher.enqueue_wake(
                    released.id,
                    "runtime_retry",
                    %{"attempts" => max(session.no_work_retry_count, 1)}
                  )

              {:error, _} ->
                :ok
            end
          end
        else
          _ = maybe_clear_session_owned_checkout(session, latest)

          Logger.info(
            "[Orchestrator] finish_retriable_no_work_session skipped release — " <>
              "ownership already moved",
            issue_id: issue.id,
            agent_id: agent_id,
            current_assignee_id: latest.assignee_id,
            current_status: latest.status,
            checkout_run_id: latest.checkout_run_id
          )
        end

      {:error, _} ->
        :ok
    end

    if provider_limit_failure?(reason) do
      pause_agent_for_provider_limit(agent_id, issue, reason)
    else
      set_agent_idle(agent_id)
    end

    {:stop, :normal, session}
  end

  defp finish_failed_session(%__MODULE__{} = session, reason) do
    issue = session.issue
    agent_id = session.agent_id
    provider_failure? = provider_fallback_failure?(reason)
    error_body = Error.comment(reason, adapter: session_adapter_name(session))

    if not provider_failure? or match?({:ok, _}, Issues.get_issue(issue.id)) do
      create_agent_comment(issue, agent_id, error_body)
    end

    case Issues.get_issue(issue.id) do
      {:ok, latest} ->
        provider_wait? = provider_failure? and goal_run_task?(latest)
        result_error? = match?({:result_error, _}, reason)
        owned_result_error? = result_error? and session_owns_exact_checkout?(latest, session)

        cond do
          owned_result_error? ->
            if latest.status == :in_progress do
              _ = Issues.clear_checkout_lock(latest, :todo)
            end

            reset_adapter_failure(agent_id)
            finalize_agent_after_completed_turn(latest, agent_id, {:error, reason})

          result_error? or not session_still_owns_failure_path?(latest, session) ->
            _ = maybe_clear_session_owned_checkout(session, latest)

            Logger.info(
              "[Orchestrator] finish_failed_session skipped block — ownership already moved",
              issue_id: issue.id,
              agent_id: agent_id,
              current_assignee_id: latest.assignee_id,
              current_status: latest.status,
              checkout_run_id: latest.checkout_run_id
            )

          provider_wait? ->
            if session_owns_exact_checkout?(latest, session) do
              goal_run_release_for_provider(latest)
            end

          true ->
            block_issue(latest)
        end

        unless owned_result_error? do
          if provider_limit_failure?(reason) or provider_wait? do
            opts = if provider_wait?, do: [keep_queue?: true], else: []
            pause_agent_for_provider_limit(agent_id, latest, reason, opts)
          else
            set_agent_idle(agent_id)
          end
        end

      {:error, _} when provider_failure? ->
        set_agent_idle(agent_id)

      {:error, _} ->
        block_issue(issue)
        set_agent_idle(agent_id)
    end

    {:stop, :normal, session}
  end

  defp normalize_result_error_provider({:result_error, subtype} = reason, adapter)
       when is_binary(subtype) and subtype != "" do
    case Error.normalize(reason, adapter: adapter) do
      %{category: category}
      when category in [:quota_exceeded, :rate_limited, :provider_unavailable] ->
        {:provider_failure, category, subtype}

      _ ->
        reason
    end
  end

  defp normalize_result_error_provider(reason, _adapter), do: reason

  # Only park when this session still owns the live failure path. A reassign,
  # force handoff, or successor run bind means someone else owns recovery.
  #
  # `fail_engine_run/2` already clears checkout to `:todo` while keeping the
  # assignee — that release is still *our* failure path and must block. Only
  # skip when ownership truly moved away from this session.
  defp session_still_owns_failure_path?(%Issue{} = latest, %__MODULE__{} = session) do
    successor_owns_checkout? =
      is_binary(latest.checkout_run_id) and is_binary(session.run_id) and
        latest.checkout_run_id != session.run_id

    reassigned_to_other? =
      is_binary(latest.assignee_id) and latest.assignee_id != session.agent_id

    already_terminal? = latest.status in [:done, :cancelled]

    not successor_owns_checkout? and not reassigned_to_other? and not already_terminal?
  end

  # Stricter than session_still_owns_failure_path?/2: when the session has a
  # run, the row is this session's only if it shows that exact run, or is the
  # row this session's own failure already released (todo, no checkout).
  defp session_owns_exact_checkout?(%Issue{} = latest, %__MODULE__{} = session) do
    session_still_owns_failure_path?(latest, session) and
      (is_nil(session.run_id) or
         (latest.assignee_id == session.agent_id and
            (latest.checkout_run_id == session.run_id or
               (latest.status == :todo and is_nil(latest.checkout_run_id) and
                  is_nil(latest.checked_out_at)))))
  end

  defp maybe_clear_session_owned_checkout(%__MODULE__{run_id: nil}, _latest), do: :ok

  defp maybe_clear_session_owned_checkout(%__MODULE__{} = session, %Issue{} = latest) do
    if latest.checkout_run_id == session.run_id and latest.assignee_id == session.agent_id do
      target = if latest.status == :in_progress, do: :todo, else: latest.status

      case Issues.clear_checkout_lock_for_run(
             latest.id,
             session.agent_id,
             session.run_id,
             target
           ) do
        {:ok, _} -> :ok
        {:error, _} -> :ok
      end
    else
      :ok
    end
  end

  @impl true
  def handle_cast(msg, state) do
    issue_id =
      case state do
        %__MODULE__{issue: %{id: id}} -> id
        _ -> nil
      end

    Logger.warning(
      "[Orchestrator] Unexpected cast (issue_id=#{inspect(issue_id)}): #{inspect(msg)}"
    )

    {:noreply, state}
  end

  @impl true
  def handle_call(:get_session_state, _from, %__MODULE__{} = session) do
    {:reply,
     %{
       issue_id: session.issue.id,
       agent_id: session.agent_id,
       session_id: session.session_id,
       run_id: session.run_id,
       status: session.status,
       turn_count: session.turn_count
     }, session}
  end

  def handle_call({:stop_if_owner, agent_id, run_id, reason}, _from, %__MODULE__{} = session) do
    if session.agent_id == agent_id and session.run_id == run_id do
      {:stop, reason, :ok, session}
    else
      {:reply, {:error, :not_running}, session}
    end
  end

  @impl true
  def handle_call(:runtime_admission_state, _from, %__MODULE__{} = session) do
    holder_pid = runtime_admission_holder(session)

    {:reply,
     %{
       token: session.runtime_admission_token,
       execution_class: session.runtime_admission_class,
       holder_pid: holder_pid,
       controller_pid: self()
     }, session}
  end

  defp runtime_admission_holder(%__MODULE__{session_id: nil}), do: self()

  defp runtime_admission_holder(%__MODULE__{session_id: session_id}) do
    case Cympho.AdapterSessions.owner(session_id) do
      {:ok, pid} -> pid
      # Once an adapter session id exists, silently rebinding a recovered claim
      # to the controller would be unsafe: the worker ledger may simply be in
      # its bounded restart window. Return an invalid holder so admission stays
      # fail-closed and retries recovery until the worker is visible again.
      _ -> nil
    end
  end

  @impl true
  def terminate(reason, %__MODULE__{} = session) do
    cleanup_result = cleanup_adapter_session(session.session_id, reason)

    if cleanup_result == :ok do
      settle_cancelled_turn_usage(session)
      _ = release_runtime_admission(session)
      finalize_active_run_on_shutdown(session, reason)

      if dispatcher = Process.whereis(Cympho.Orchestrator.Dispatcher) do
        send(dispatcher, {:session_ended, session.issue.id, reason})
      end
    end

    Logger.info("[Orchestrator] terminated",
      issue_id: session.issue.id,
      agent_id: session.agent_id,
      reason: inspect(reason)
    )

    :ok
  end

  # A stopped turn can still be billed while its run is active. Do not run its actions.
  defp settle_cancelled_turn_usage(%__MODULE__{session_id: session_id, run_id: run_id})
       when not is_nil(session_id) and is_binary(run_id) do
    usage =
      receive do
        {:turn_ended_with_error, ^session_id, _reason, usage} when is_map(usage) -> usage
        {:turn_completed, ^session_id, result} when is_map(result) -> result
      after
        0 -> nil
      end

    if is_map(usage) do
      attrs = extract_run_attrs(usage)

      with {:ok, run} <- HeartbeatEngine.get_run(run_id),
           {:ok, _} <- HeartbeatEngine.record_stopped_turn_usage(run, attrs) do
        :ok
      else
        {:error, reason} -> log_usage_drain_failure(run_id, reason)
      end
    end

    :ok
  rescue
    error -> log_usage_drain_failure(run_id, error)
  catch
    :exit, why -> log_usage_drain_failure(run_id, {:exit, why})
  end

  defp settle_cancelled_turn_usage(_session), do: :ok

  defp log_usage_drain_failure(run_id, reason) do
    Logger.warning("[Orchestrator] failed to settle stopped-turn usage",
      run_id: run_id,
      reason: inspect(reason)
    )

    :ok
  end

  defp cleanup_adapter_session(nil, _reason), do: :ok

  defp cleanup_adapter_session(session_id, :normal) do
    Cympho.AdapterSessions.wait_for_exit(session_id, @adapter_cleanup_timeout_ms)
  end

  defp cleanup_adapter_session(session_id, reason) do
    Cympho.AdapterSessions.cancel_and_wait(session_id, reason, @adapter_cleanup_timeout_ms)
  end

  defp finalize_active_run_on_shutdown(%__MODULE__{run_id: nil} = session, reason) do
    if cancellation_shutdown_reason?(reason) do
      handle_owned_shutdown_result(session, fn -> cancel_issue_environment(session) end)
    else
      :ok
    end
  end

  defp finalize_active_run_on_shutdown(%__MODULE__{}, :normal), do: :ok

  defp finalize_active_run_on_shutdown(%__MODULE__{} = session, reason) do
    cancel? = cancellation_shutdown_reason?(reason)

    handle_owned_shutdown_result(session, fn ->
      case HeartbeatEngine.get_run(session.run_id) do
        {:ok, run} ->
          if active_run_status?(run.status) or cancel? do
            cancel_owned_active_run(session, reason)
          else
            :skipped
          end

        {:error, :not_found} ->
          if cancel?, do: cancel_owned_active_run(session, reason), else: :skipped
      end
    end)
  end

  defp cancel_owned_active_run(%{issue: %{id: issue_id}, run_id: run_id} = session, reason)
       when is_binary(issue_id) do
    cancel? = cancellation_shutdown_reason?(reason)

    Cympho.Repo.transaction(fn ->
      case Cympho.Repo.one(from(i in Issue, where: i.id == ^issue_id, lock: "FOR UPDATE")) do
        nil ->
          # A deleted task has no checkout or workspace left to guard; its run still has to end.
          run =
            Cympho.Repo.one(
              from(r in HeartbeatEngine.Run, where: r.id == ^run_id, lock: "FOR UPDATE")
            )

          cond do
            is_nil(run) or not active_run_status?(run.status) -> :skipped
            cancel? -> HeartbeatEngine.cancel_run(run)
            true -> HeartbeatEngine.fail_run(run, {:orchestrator_terminated, reason})
          end

        %Issue{} = current ->
          run =
            Cympho.Repo.one(
              from(r in HeartbeatEngine.Run, where: r.id == ^run_id, lock: "FOR UPDATE")
            )

          cond do
            run && active_run_status?(run.status) ->
              with :ok <- release_locked(current, session) do
                if cancel? do
                  HeartbeatEngine.cancel_run(run)
                else
                  HeartbeatEngine.fail_run(run, {:orchestrator_terminated, reason})
                end
              end

            cancel? ->
              release_locked(current, session)

            true ->
              :skipped
          end
      end
    end)
  end

  defp cancel_owned_active_run(_session, _reason), do: :skipped

  defp handle_owned_shutdown_result(session, cleanup) do
    case cleanup.() do
      {:ok, {:ok, _run}} -> :ok
      {:ok, :ok} -> :ok
      {:ok, :skipped} -> :skipped
      :skipped -> :skipped
      {:ok, {:error, why}} -> log_owned_shutdown_failure(session, why)
      {:error, why} -> log_owned_shutdown_failure(session, why)
    end
  rescue
    error -> log_owned_shutdown_failure(session, Exception.message(error))
  catch
    kind, why -> log_owned_shutdown_failure(session, {kind, why})
  end

  defp log_owned_shutdown_failure(session, why) do
    Logger.warning("shutdown cleanup incomplete",
      component: "orchestrator",
      company_id: Map.get(session.issue, :company_id),
      issue_id: Map.get(session.issue, :id),
      agent_id: session.agent_id,
      run_id: session.run_id,
      reason: inspect(why)
    )

    {:error, why}
  end

  defp cancel_issue_environment(%__MODULE__{issue: %{id: issue_id}} = session)
       when is_binary(issue_id) do
    Cympho.Repo.transaction(fn ->
      case Cympho.Repo.one(from(i in Issue, where: i.id == ^issue_id, lock: "FOR UPDATE")) do
        %Issue{} = current -> release_locked(current, session)
        nil -> :skipped
      end
    end)
  end

  defp cancel_issue_environment(_session), do: :skipped

  defp release_locked(current, session) do
    cond do
      not session_owns_issue_environment?(current, session.issue, session) ->
        :skipped

      not shutdown_execution_stopped?(current.id) ->
        {:error, :cleanup_pending}

      true ->
        Cympho.Workspaces.cancel_and_release_for_issue(current, %{
          reason: "orchestrator_shutdown",
          company_id: current.company_id
        })
    end
  end

  defp shutdown_execution_stopped?(issue_id) do
    controller = whereis(issue_id)
    other_controller? = is_pid(controller) and controller != self() and Process.alive?(controller)

    not other_controller? and Cympho.AdapterSessions.owners_for_issue(issue_id) == {:ok, []}
  end

  defp session_owns_issue_environment?(%Issue{} = current, snapshot, %__MODULE__{} = session) do
    same_company? =
      is_binary(current.company_id) and current.company_id == Map.get(snapshot, :company_id)

    same_agent? = is_binary(session.agent_id) and current.assignee_id == session.agent_id

    same_company? and same_agent? and
      current.execution_workspace_id == Map.get(snapshot, :execution_workspace_id) and
      execution_ownership_matches?(current, snapshot, session.run_id)
  end

  defp execution_ownership_matches?(%Issue{} = current, _snapshot, run_id)
       when is_binary(run_id) do
    current.checkout_run_id == run_id
  end

  defp execution_ownership_matches?(%Issue{} = current, snapshot, nil) do
    snapshot_checked_out_at = Map.get(snapshot, :checked_out_at)
    snapshot_lock_version = Map.get(snapshot, :lock_version)

    is_nil(current.checkout_run_id) and
      not is_nil(current.checked_out_at) and
      match?(%DateTime{}, snapshot_checked_out_at) and
      DateTime.compare(current.checked_out_at, snapshot_checked_out_at) == :eq and
      is_integer(snapshot_lock_version) and
      current.lock_version == snapshot_lock_version
  end

  defp execution_ownership_matches?(_current, _snapshot, _other), do: false

  defp active_run_status?(status), do: status in ["pending", "queued", "running"]

  defp cancellation_shutdown_reason?(:shutdown), do: true
  defp cancellation_shutdown_reason?({:shutdown, _detail}), do: true
  defp cancellation_shutdown_reason?({:runtime_stop, _detail}), do: true
  defp cancellation_shutdown_reason?(:operator_stop), do: true
  defp cancellation_shutdown_reason?(:issue_terminal), do: true
  defp cancellation_shutdown_reason?(_reason), do: false

  ## Private — HeartbeatEngine integration

  defp create_pending_run(
         session,
         issue,
         agent_id,
         adapter_override \\ nil,
         runtime_config_override \\ nil
       ) do
    try do
      {configured_adapter, configured_runtime} =
        case safe_get_agent(agent_id) do
          {:ok, agent} -> {agent |> agent_adapter() |> adapter_name(), agent_config(agent)}
          {:error, _} -> {"claude_code", %{}}
        end

      adapter = adapter_override || configured_adapter
      runtime_config = runtime_config_override || configured_runtime

      run_attrs = %{
        company_id: Map.get(issue, :company_id),
        agent_id: agent_id,
        issue_id: issue.id,
        adapter: adapter,
        invocation_source: Keyword.get(session.opts || [], :invocation_source, "heartbeat"),
        run_metadata: runtime_identity_metadata(adapter, runtime_config),
        bind_checkout: true
      }

      case HeartbeatEngine.create_run(run_attrs) do
        {:ok, run} ->
          {:ok, %{session | run_id: run.id, completed_call_ids: MapSet.new()}}

        {:error, reason} ->
          Logger.warning("[Orchestrator] Failed to create engine run: #{inspect(reason)}")
          {:error, reason}
      end
    rescue
      e ->
        Logger.warning("[Orchestrator] Failed to create engine run: #{inspect(e)}")
        {:error, {:run_creation_failed, Exception.message(e)}}
    end
  end

  defp runtime_identity_metadata(adapter, config) when is_map(config) do
    runtime =
      %{
        "provider" => config_value(config, "provider") || adapter_name(adapter),
        "model" => config_value(config, "model")
      }
      |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
      |> Map.new()

    %{"runtime" => runtime}
  end

  defp runtime_identity_metadata(adapter, _config),
    do: %{"runtime" => %{"provider" => adapter_name(adapter)}}

  # Preflight priced the run against its resolved adapter config (env,
  # overrides and profile applied). Record that identity and snapshot on the
  # run so settlement uses exactly what admission checked.
  defp resolved_runtime_metadata(module, config, %Cympho.RuntimeContext{metadata: metadata})
       when is_map(config) do
    identity = runtime_identity_metadata(Adapters.ModelCompatibility.adapter_key(module), config)

    case metadata["pricing"] do
      nil -> identity
      pricing -> Map.put(identity, "pricing", pricing)
    end
  end

  defp resolved_runtime_metadata(_module, _config, _runtime_context), do: %{}

  defp config_value(config, "provider"),
    do: Map.get(config, "provider") || Map.get(config, :provider)

  defp config_value(config, "model"),
    do: Map.get(config, "model") || Map.get(config, :model)

  defp config_value(_config, _key), do: nil

  defp safe_get_agent(agent_id) do
    Agents.get_agent(agent_id)
  rescue
    _ -> {:error, :not_found}
  end

  defp agent_adapter(agent), do: Map.get(agent, :adapter)

  defp agent_config(agent) do
    Map.merge(Map.get(agent, :config, %{}) || %{}, Map.get(agent, :runtime_config, %{}) || %{})
  end

  defp adapter_name(nil), do: "claude_code"
  defp adapter_name(adapter), do: to_string(adapter)

  defp build_agent_map(session) do
    configured_adapter = Keyword.get(session.opts || [], :adapter)
    configured_adapter_config = Keyword.get(session.opts || [], :adapter_config)

    case safe_get_agent(session.agent_id) do
      {:ok, agent} ->
        %{
          adapter: configured_adapter || agent_adapter(agent),
          config: configured_adapter_config || agent_config(agent)
        }

      {:error, _} ->
        %{
          adapter: configured_adapter,
          config: configured_adapter_config || %{}
        }
    end
  end

  defp prepare_runtime(%__MODULE__{issue: %Issue{} = issue} = session) do
    case safe_get_agent(session.agent_id) do
      {:ok, %Cympho.Agents.Agent{} = agent} ->
        opts =
          session.opts
          |> Keyword.take([:adapter, :adapter_config, :skills, :cwd])
          |> Keyword.put(:run_id, session.run_id)

        case Runtime.preflight(issue, agent, opts) do
          {:ok, context} ->
            {:ok, context.adapter, context.adapter_config, context}

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        prepare_legacy_runtime(session)
    end
  end

  defp prepare_runtime(%__MODULE__{} = session), do: prepare_legacy_runtime(session)

  defp prepare_runtime(%__MODULE__{issue: %Issue{} = issue} = session, profile)
       when is_map(profile) do
    case safe_get_agent(session.agent_id) do
      {:ok, %Cympho.Agents.Agent{} = agent} ->
        with {:ok, adapter} <- profile_adapter(profile) do
          opts =
            session.opts
            |> Keyword.take([:skills, :cwd])
            |> Keyword.put(:run_id, session.run_id)
            |> Keyword.put(:adapter, adapter)
            |> Keyword.put(:adapter_config, profile.config || %{})
            |> Keyword.put(:runtime_profile_id, profile.id)
            |> Keyword.put(:runtime_env, profile_env(profile))

          case Runtime.preflight(issue, agent, opts) do
            {:ok, context} -> {:ok, context.adapter, context.adapter_config, context}
            {:error, reason} -> {:error, reason}
          end
        end

      _ ->
        {:error, :not_found}
    end
  end

  defp prepare_legacy_runtime(%__MODULE__{} = session) do
    agent_map = build_agent_map(session)

    if Runtime.managed_checkout_required?(agent_map.adapter) do
      Runtime.local_workspace_refusal()
    else
      case Adapters.resolve(agent_map) do
        {:ok, module, config} -> {:ok, module, config, nil}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp run_opts(session, config, nil) do
    skills = Keyword.get(session.opts || [], :skills, [])
    [skills: skills, config: config, run_id: session.run_id]
  end

  defp run_opts(session, _config, %Cympho.RuntimeContext{} = context) do
    [
      run_id: session.run_id,
      skills: context.skills,
      config: context.adapter_config,
      cwd: context.cwd,
      env: context.env,
      runtime_context: context
    ]
  end

  defp start_runtime_session(session, module, config, runtime_context) do
    admission_server = runtime_admission_server(session)

    case RuntimeAdmission.checkout(module, admission_server) do
      {:ok, token} ->
        claimed_session = %{
          session
          | runtime_admission_token: token,
            runtime_admission_class: Adapter.execution_class(module)
        }

        start_admitted_runtime_session(
          claimed_session,
          module,
          config,
          runtime_context
        )

      {:error, reason} ->
        cancel_pending_engine_run(session)
        {:error, {:runtime_admission_deferred, reason}}
    end
  end

  defp start_admitted_runtime_session(session, module, config, runtime_context) do
    case start_engine_run(session, resolved_runtime_metadata(module, config, runtime_context)) do
      :ok ->
        wake_context = runtime_wake_context(session)
        prompt_context = project_prompt_runtime_context(module, runtime_context)
        additions = adapter_additions_bytes(module, config)

        opts =
          session
          |> run_opts(config, runtime_context)
          |> Keyword.put(:wake_context, wake_context)
          |> Keyword.put(:runtime_issue_id, session.issue.id)
          |> put_legacy_runtime_owner(session, module, runtime_context)
          |> Keyword.put(
            :runtime_admission_claim,
            {
              session.runtime_admission_token,
              runtime_admission_server(session),
              session.runtime_admission_class
            }
          )

        budget_opts =
          opts
          |> Keyword.put(:runtime_context, prompt_context)
          |> Keyword.put(:adapter_additions_bytes, additions)

        case check_prompt_budget(session, budget_opts) do
          {:ok, budgeted_prompt, prompt_meta} ->
            opts =
              opts
              |> Keyword.put(:budgeted_prompt, budgeted_prompt)
              |> Keyword.put(:prompt_meta, prompt_meta)
              |> Keyword.put(:omissions, prompt_meta.omissions)
              |> Keyword.put(:adapter_additions_bytes, additions)

            if initial_runtime_attempt?(session) do
              consume_pending_wakes(session.agent_id, session.issue.id)
            end

            session = schedule_heartbeat_tick(session)

            try do
              session_id = module.run(session.issue, session.agent_id, self(), opts)

              case ensure_worker_adopted(session, session_id) do
                :ok ->
                  # Reset adapter-session liveness tracking for the new attempt.
                  # Registration is mandatory, but the periodic checker still
                  # distinguishes a later worker disappearance from this startup path.
                  {:ok,
                   %{
                     session
                     | session_id: session_id,
                       runtime_context: runtime_context,
                       adapter_session_seen?: true,
                       adapter_session_misses: 0
                   }}

                {:error, _reason} ->
                  _ =
                    Cympho.AdapterSessions.cancel_and_wait(
                      session_id,
                      :adapter_start_failed,
                      @adapter_cleanup_timeout_ms
                    )

                  _ = release_runtime_admission(session)
                  failed_session = %{session | session_id: session_id}
                  fail_engine_run(failed_session, {:adapter_start_failed, :worker_unregistered})
                  {:error, {:adapter_start_failed, :worker_unregistered}}
              end
            rescue
              _exception ->
                _ = release_runtime_admission(session)
                fail_engine_run(session, {:adapter_start_failed, :crashed})
                {:error, {:adapter_start_failed, :crashed}}
            catch
              _kind, _reason ->
                _ = release_runtime_admission(session)
                fail_engine_run(session, {:adapter_start_failed, :exited})
                {:error, {:adapter_start_failed, :exited}}
            end

          {:error, {:prompt_input_budget_exceeded, _details} = error} ->
            _ = release_runtime_admission(session)
            fail_engine_run(session, error)
            {:error, error}
        end

      {:error, reason} ->
        _ = release_runtime_admission(session)
        fail_engine_run(session, {:engine_run_start_failed, reason})
        {:error, {:engine_run_start_failed, reason}}
    end
  end

  defp runtime_wake_context(%__MODULE__{no_work_retry_count: count}) when count > 0 do
    {"runtime_retry", %{"attempts" => count}}
  end

  defp runtime_wake_context(%__MODULE__{fallback_errors: []} = session) do
    # Snapshot the most-recent pending wake before consuming so we can surface
    # it to the agent's prompt as wake_context. Without this the agent only
    # sees the issue and has to infer "why am I being run."
    peek_pending_wake(session.agent_id, session.issue.id)
  end

  defp runtime_wake_context(%__MODULE__{fallback_errors: fallback_errors}) do
    {"runtime_fallback", %{"attempts" => length(fallback_errors)}}
  end

  defp ensure_worker_adopted(%__MODULE__{} = session, session_id) do
    with {:ok, worker_pid} <- Cympho.AdapterSessions.owner(session_id),
         :ok <-
           RuntimeAdmission.adopt(
             session.runtime_admission_token,
             worker_pid,
             runtime_admission_server(session)
           ) do
      :ok
    else
      error -> {:error, error}
    end
  end

  defp initial_runtime_attempt?(%__MODULE__{fallback_errors: [], no_work_retry_count: 0}),
    do: true

  defp initial_runtime_attempt?(_session), do: false

  defp check_prompt_budget(%__MODULE__{} = session, opts) do
    merged_opts = Keyword.merge(session.opts || [], opts)
    Cympho.AgentPrompt.build_budgeted(session.issue, session.agent_id, merged_opts)
  end

  # Lets the operator monitor attribute legacy runs that have no RuntimeContext.
  defp put_legacy_runtime_owner(opts, session, module, nil) do
    case Map.get(session.issue, :company_id) do
      company_id when is_binary(company_id) ->
        Keyword.put(opts, :runtime_owner, {company_id, session.agent_id, module})

      _ ->
        opts
    end
  end

  defp put_legacy_runtime_owner(opts, _session, _module, _runtime_context), do: opts

  defp project_prompt_runtime_context(module, %Cympho.RuntimeContext{} = context) do
    if function_exported?(module, :prompt_runtime_context, 1) do
      module.prompt_runtime_context(context)
    else
      context
    end
  end

  defp project_prompt_runtime_context(_module, context), do: context

  defp adapter_additions_bytes(module, config) do
    cond do
      function_exported?(module, :adapter_additions_bytes, 1) ->
        module.adapter_additions_bytes(config)

      function_exported?(module, :adapter_additions_bytes, 0) ->
        module.adapter_additions_bytes()

      true ->
        1
    end
  end

  defp maybe_start_provider_fallback(%__MODULE__{} = session, reason) do
    if provider_fallback_failure?(reason) do
      session
      |> ensure_fallback_profile_ids()
      |> start_next_provider_fallback(reason)
    else
      :none
    end
  end

  defp ensure_fallback_profile_ids(%__MODULE__{fallback_profile_ids: ids} = session)
       when is_list(ids),
       do: session

  defp ensure_fallback_profile_ids(%__MODULE__{} = session) do
    ids =
      case safe_get_agent(session.agent_id) do
        {:ok, agent} ->
          # A typed backup replaces any legacy explicit list.
          case Cympho.RuntimeProfiles.backup_profile(agent) do
            nil -> Cympho.RuntimeProfiles.fallback_profile_ids(agent)
            profile -> [profile]
          end

        {:error, _} ->
          []
      end

    %{session | fallback_profile_ids: ids}
  end

  defp start_next_provider_fallback(%__MODULE__{fallback_profile_ids: []}, _reason), do: :none

  defp start_next_provider_fallback(
         %__MODULE__{fallback_profile_ids: [entry | rest]} = session,
         reason
       ) do
    case resolve_fallback(entry) do
      nil ->
        %{session | fallback_profile_ids: rest}
        |> start_next_provider_fallback(reason)

      profile ->
        attempt_base =
          session
          |> Map.put(:fallback_profile_ids, rest)
          |> Map.put(:fallback_errors, session.fallback_errors ++ [{profile.id, reason}])
          |> Map.put(:no_work_retry_count, 0)
          |> Map.put(:session_id, nil)
          |> Map.put(:tool_traces, %{})
          |> Map.put(:runtime_context, nil)

        case create_pending_run(
               attempt_base,
               session.issue,
               session.agent_id,
               profile.adapter,
               profile.config || %{}
             ) do
          {:ok, attempt_session} ->
            case prepare_runtime(attempt_session, profile) do
              {:ok, module, config, runtime_context} ->
                case start_runtime_session(attempt_session, module, config, runtime_context) do
                  {:ok, fallback_session} ->
                    create_agent_comment(
                      session.issue,
                      session.agent_id,
                      "#{provider_fallback_label(reason)} on #{runtime_label(session)}; #{fallback_retry_text(profile)}"
                    )

                    {:ok, fallback_session}

                  {:error, start_error} ->
                    {:error, start_error}
                end

              {:error, fallback_error} ->
                fail_engine_run(
                  attempt_session,
                  {:fallback_preflight_failed, profile.id, fallback_error}
                )

                %{attempt_session | fallback_profile_ids: rest}
                |> start_next_provider_fallback(reason)
            end

          {:error, ownership_error} ->
            {:error, ownership_error}
        end
    end
  end

  defp resolve_fallback(%{} = profile), do: profile
  defp resolve_fallback(profile_id), do: Cympho.RuntimeProfiles.get(profile_id)

  defp fallback_retry_text(%{id: "backup", name: name}),
    do: "retrying with the backup runtime (#{name})."

  defp fallback_retry_text(profile),
    do: "retrying with runtime profile #{profile.name} (`#{profile.id}`)."

  defp provider_limit_failure?({:provider_failure, category, _detail})
       when category in [:quota_exceeded, :rate_limited],
       do: true

  defp provider_limit_failure?({:http_error, 429, _detail}), do: true
  defp provider_limit_failure?(_reason), do: false

  defp provider_fallback_failure?(reason) do
    provider_limit_failure?(reason) or transient_provider_failure?(reason)
  end

  defp transient_provider_failure?({:provider_failure, :provider_unavailable, _detail}),
    do: true

  defp transient_provider_failure?({:http_error, status, _detail})
       when status in [500, 502, 503, 504, 529],
       do: true

  defp transient_provider_failure?(_reason), do: false

  defp provider_fallback_label(reason) do
    cond do
      provider_limit_failure?(reason) -> "Provider limit hit"
      transient_provider_failure?(reason) -> "Provider temporarily unavailable"
      true -> "Provider retry requested"
    end
  end

  defp pause_agent_for_provider_limit(agent_id, %Issue{} = issue, reason, opts \\ []) do
    # The queued work remains available if the agent is resumed.
    keep_queue? =
      Keyword.get_lazy(opts, :keep_queue?, fn -> goal_run_running?(issue.company_id) end)

    reason_text =
      if keep_queue? do
        "Provider circuit breaker paused this agent after #{provider_limit_label(reason)}. " <>
          "The hands-off run resumes this agent automatically; check credentials, quota or " <>
          "a backup runtime if it keeps happening."
      else
        "Provider circuit breaker paused this agent after #{provider_limit_label(reason)}. " <>
          "Fix credentials, quota, or a backup runtime, then resume the agent."
      end

    comment_body =
      if keep_queue? do
        "Provider circuit breaker paused this agent and kept its queue and wakes for the " <>
          "hands-off run. #{reason_text}"
      else
        {:ok, cancelled_wakes} = Cympho.Wakes.cancel_agent_wakes(agent_id, reason_text)

        "Provider circuit breaker paused this agent and cancelled #{cancelled_wakes} queued " <>
          "#{pluralize(cancelled_wakes, "wake")} for this agent. #{reason_text}"
      end

    case Agents.pause_agent(agent_id, reason_text, rehome?: not keep_queue?) do
      {:ok, %{pause_reason: ^reason_text}} ->
        create_system_comment(issue, comment_body)

      # A budget hard stop already holds the agent and stands (`Agents.pause_agent/3`):
      # this breaker paused nothing, so it announces nothing.
      {:ok, _budget_stop_stands} ->
        :ok

      {:error, error} ->
        Logger.warning("[Orchestrator] Failed to pause agent after provider circuit breaker trip",
          component: "orchestrator",
          company_id: issue.company_id,
          issue_id: issue.id,
          agent_id: agent_id,
          reason: inspect(error)
        )

        set_agent_error(agent_id)
    end
  end

  defp provider_limit_label({:provider_failure, :quota_exceeded, _detail}), do: "quota exhaustion"

  defp provider_limit_label({:provider_failure, :rate_limited, _detail}),
    do: "provider rate limiting"

  defp provider_limit_label({:http_error, 429, _detail}), do: "provider rate limiting"

  defp provider_limit_label({:provider_failure, :provider_unavailable, _detail}),
    do: "a provider outage"

  defp provider_limit_label({:http_error, status, _detail})
       when status in [500, 502, 503, 504, 529],
       do: "a provider outage"

  defp provider_limit_label(_reason), do: "provider limit failure"

  defp pluralize(1, noun), do: noun
  defp pluralize(_count, noun), do: noun <> "s"

  defp maybe_start_no_work_retry(%__MODULE__{} = session, reason) do
    if no_work_failure?(reason, session) and session.no_work_retry_count < @max_no_work_retries do
      attempt_base =
        session
        |> Map.put(:no_work_retry_count, session.no_work_retry_count + 1)
        |> Map.put(:session_id, nil)
        |> Map.put(:tool_traces, %{})
        |> Map.put(:runtime_context, nil)

      case create_pending_run(
             attempt_base,
             session.issue,
             session.agent_id,
             session_adapter_name(session)
           ) do
        {:ok, attempt_session} ->
          case prepare_retry_runtime(attempt_session, session) do
            {:ok, module, config, runtime_context} ->
              case start_runtime_session(attempt_session, module, config, runtime_context) do
                {:ok, retry_session} ->
                  create_agent_comment(
                    session.issue,
                    session.agent_id,
                    "No usable adapter output from #{runtime_label(session)}; retrying once with the same runtime before blocking. Reason: #{format_no_work_reason(reason)}."
                  )

                  {:ok, retry_session}

                {:error, start_error} ->
                  {:error, start_error}
              end

            {:error, retry_error} ->
              fail_engine_run(attempt_session, {:runtime_retry_preflight_failed, retry_error})
              :none
          end

        {:error, ownership_error} ->
          {:error, ownership_error}
      end
    else
      :none
    end
  end

  defp native_overflow_or_fallback(session, {:prompt_input_budget_exceeded, %{}} = reason) do
    if match?(
         %Cympho.RuntimeContext{adapter: Cympho.Adapters.NativeAdapter},
         session.runtime_context
       ) do
      {:native_overflow, reason}
    else
      maybe_start_provider_fallback(session, reason)
    end
  end

  defp native_overflow_or_fallback(session, reason),
    do: maybe_start_provider_fallback(session, reason)

  defp stop_before_adapter_dispatch(
         %__MODULE__{} = session,
         {:runtime_admission_deferred, reason}
       ) do
    create_runtime_admission_comment_once(
      session.issue,
      "Runtime start deferred: #{format_runtime_admission_reason(reason)} Work remains queued for retry."
    )

    set_agent_idle(session.agent_id)
    {:stop, :normal, session}
  end

  defp stop_before_adapter_dispatch(
         %__MODULE__{} = session,
         {:adapter_start_failed, _kind}
       ) do
    create_system_comment(
      session.issue,
      "Runtime start failed before the adapter session became active. Work remains queued for retry."
    )

    set_agent_idle(session.agent_id)
    {:stop, :normal, session}
  end

  defp stop_before_adapter_dispatch(
         %__MODULE__{} = session,
         {:engine_run_start_failed, _reason}
       ) do
    create_system_comment(
      session.issue,
      "Runtime run startup failed before adapter dispatch. Work remains queued for retry."
    )

    set_agent_idle(session.agent_id)
    {:stop, :normal, session}
  end

  # Global change 4: overflow of the attempted profile (including a fallback) parks an owned
  # task. It does not mean the primary profile would exceed the budget on the next poll.
  defp stop_before_adapter_dispatch(
         %__MODULE__{} = session,
         {:prompt_input_budget_exceeded, details}
       ) do
    with {:ok, latest} <- Issues.get_issue(session.issue.id),
         true <- session_owns_exact_checkout?(latest, session) || {:error, :ownership_changed},
         {:ok, blocked} <-
           Issues.update_issue(latest, %{
             status: :blocked,
             assignee_id: nil,
             checkout_run_id: nil,
             checked_out_at: nil
           }) do
      create_system_comment(
        blocked,
        "Runtime start aborted: Protected prompt content (#{details.required_bytes} bytes) " <>
          "exceeds the configured input budget (#{details.budget_bytes} bytes) " <>
          "by #{details.excess_bytes} bytes. Task blocked so it is not retried on every poll. " <>
          "Shorten its description or its latest review feedback, or raise the input budget, " <>
          "then move it back to todo."
      )

      _ =
        Cympho.Wakes.cancel_issue_wakes(blocked.id, "Prompt input budget exceeded; task blocked")
    else
      {:error, reason} ->
        Logger.info("Skipped over-budget task block",
          component: "orchestrator",
          company_id: session.issue.company_id,
          issue_id: session.issue.id,
          agent_id: session.agent_id,
          run_id: session.run_id,
          reason: inspect(reason)
        )
    end

    set_agent_idle(session.agent_id)
    {:stop, :normal, session}
  end

  defp stop_before_adapter_dispatch(%__MODULE__{} = session, reason) do
    Logger.warning("[Orchestrator] Stopping before adapter dispatch because run startup failed",
      issue_id: session.issue.id,
      agent_id: session.agent_id,
      error: inspect(reason)
    )

    {:stop, :normal, session}
  end

  defp create_runtime_admission_comment_once(issue, body) do
    exists? =
      Cympho.Repo.exists?(
        from(comment in Cympho.Comments.Comment,
          where:
            comment.issue_id == ^issue.id and comment.author_type == "system" and
              comment.body == ^body
        )
      )

    unless exists? do
      create_system_comment(issue, body)
    end
  end

  defp format_runtime_admission_reason(:local_slots_exhausted),
    do: "this host's local runtime slots are full."

  defp format_runtime_admission_reason(:host_memory_low),
    do: "this host does not currently have enough free memory for another local runtime."

  defp format_runtime_admission_reason(:host_memory_unknown),
    do: "Cympho could not verify safe host memory for another local runtime."

  defp format_runtime_admission_reason(:admission_unavailable),
    do: "the host runtime admission service is unavailable."

  defp format_runtime_admission_reason(_reason),
    do: "the host cannot safely admit another local runtime."

  defp runtime_admission_server(%__MODULE__{opts: opts}) do
    Keyword.get(opts || [], :runtime_admission_server, RuntimeAdmission)
  end

  defp release_runtime_admission(%__MODULE__{runtime_admission_token: nil} = session), do: session

  defp release_runtime_admission(%__MODULE__{} = session) do
    RuntimeAdmission.release(session.runtime_admission_token, runtime_admission_server(session))

    %{
      session
      | runtime_admission_token: nil,
        runtime_admission_class: nil
    }
  end

  defp release_after_adapter_exit(%__MODULE__{} = session) do
    case Cympho.AdapterSessions.wait_for_exit(session.session_id, @adapter_cleanup_timeout_ms) do
      :ok -> release_runtime_admission(session)
      _ -> session
    end
  end

  # Single same-runtime retry for failures that produced no usable work.
  # Zero-progress stall/max-run timeouts (empty tool_traces) burn a human-
  # visible block without tool evidence — reuse the no_output/parse_error path.
  defp no_work_failure?(:no_output, _session), do: true
  defp no_work_failure?({:parse_error, _detail}, _session), do: true

  defp no_work_failure?(reason, %__MODULE__{tool_traces: tool_traces})
       when reason in [:stall_timeout, :max_run_timeout] and map_size(tool_traces) == 0 do
    true
  end

  defp no_work_failure?(_reason, _session), do: false

  defp prepare_retry_runtime(%__MODULE__{} = attempt_session, %__MODULE__{} = previous_session) do
    case previous_runtime_profile_id(previous_session) do
      profile_id when is_binary(profile_id) and profile_id != "" ->
        case retry_profile(attempt_session, profile_id) do
          nil -> prepare_runtime(attempt_session)
          profile -> prepare_runtime(attempt_session, profile)
        end

      _ ->
        prepare_runtime(attempt_session)
    end
  end

  defp retry_profile(%__MODULE__{} = session, "backup") do
    case safe_get_agent(session.agent_id) do
      {:ok, agent} -> Cympho.RuntimeProfiles.backup_profile(agent)
      {:error, _} -> nil
    end
  end

  defp retry_profile(_session, profile_id), do: Cympho.RuntimeProfiles.get(profile_id)

  defp previous_runtime_profile_id(%__MODULE__{
         runtime_context: %Cympho.RuntimeContext{metadata: metadata}
       })
       when is_map(metadata) do
    Map.get(metadata, "runtime_profile_id") || Map.get(metadata, :runtime_profile_id)
  end

  defp previous_runtime_profile_id(_session), do: nil

  defp format_no_work_reason(:no_output), do: "no output"

  defp format_no_work_reason({:parse_error, detail}),
    do: "malformed adapter output (#{inspect(detail)})"

  defp format_no_work_reason(:stall_timeout),
    do: "stall timeout with no tool progress"

  defp format_no_work_reason(:max_run_timeout),
    do: "max run timeout with no tool progress"

  defp format_no_work_reason(reason), do: inspect(reason)

  defp profile_adapter(%{adapter: adapter}) when is_binary(adapter) and adapter != "" do
    {:ok, String.to_existing_atom(adapter)}
  rescue
    ArgumentError -> {:error, {:unknown_adapter, adapter}}
  end

  defp profile_adapter(%{adapter: adapter}) when is_atom(adapter), do: {:ok, adapter}
  defp profile_adapter(_profile), do: {:error, :unknown_adapter}

  defp profile_env(%{runtime_config: runtime_config}) when is_map(runtime_config) do
    Map.get(runtime_config, "env") || Map.get(runtime_config, :env) || %{}
  end

  defp profile_env(_profile), do: %{}

  defp runtime_label(%__MODULE__{} = session) do
    case session_adapter_name(session) do
      nil -> "the current runtime"
      adapter -> adapter
    end
  end

  defp handle_preflight_or_resolution_error(session, error)
       when error in [:unknown_adapter, :no_adapter_available] or
              (is_tuple(error) and tuple_size(error) > 0 and
                 elem(error, 0) in [:config_invalid, :no_adapter_available]) do
    handle_resolution_error(session, error)
  end

  defp handle_preflight_or_resolution_error(session, error) do
    handle_preflight_error(session, error)
  end

  defp handle_resolution_error(session, error) do
    handle_adapter_error(session, error)
  end

  defp consume_pending_wakes(agent_id, issue_id) do
    Cympho.HeartbeatEngine.WakeupQueue.consume_for(agent_id, issue_id)
  rescue
    _ -> :ok
  end

  # Returns the most-recent pending wake for this agent+issue pair, or nil if
  # the agent was dispatched without an explicit wake (e.g. first poll). The
  # value is shaped as `{reason, metadata}` and consumed by AgentPrompt's
  # wake_context_block to render a "why you're running this turn" preamble.
  defp peek_pending_wake(agent_id, issue_id) do
    import Ecto.Query, only: [from: 2]
    alias Cympho.Wakes.AgentWake

    query =
      from(w in AgentWake,
        where:
          w.agent_id == ^agent_id and
            w.issue_id == ^issue_id and
            w.status == "pending",
        order_by: [desc: w.inserted_at],
        limit: 1
      )

    case Cympho.Repo.one(query) do
      nil -> nil
      %AgentWake{reason: reason, metadata: metadata} -> {reason, metadata || %{}}
    end
  rescue
    _ -> nil
  end

  defp handle_preflight_error(session, reason) do
    issue = session.issue
    agent_id = session.agent_id

    Logger.warning(
      "[Orchestrator] Runtime preflight failed for issue #{issue.id}: #{inspect(reason)}"
    )

    fail_engine_run(session, reason)

    create_agent_comment(
      issue,
      agent_id,
      "Runtime preflight failed: #{format_preflight_error(reason)}"
    )

    if retryable_preflight_error?(reason) do
      release_issue_after_adapter_error(issue)
    else
      block_issue(issue)
    end

    set_agent_idle(agent_id)

    {:stop, :normal, session}
  end

  defp retryable_preflight_error?(:company_paused), do: true
  defp retryable_preflight_error?({:agent_unavailable, _status}), do: true
  # The refusal is a property of the runtime and its policy, not of this
  # issue: keep the issue queued until the owner fixes billing.
  defp retryable_preflight_error?({:budget_unpriceable_runtime, _info}), do: true
  defp retryable_preflight_error?(_reason), do: false

  defp format_preflight_error({:agent_unavailable, status}),
    do: "agent is #{status}"

  defp format_preflight_error({:budget_blocked, info}),
    do:
      "budget policy #{info.policy_id} is exhausted for #{info.scope} scope in the #{info.period} period"

  defp format_preflight_error({:budget_unpriceable_runtime, info}),
    do: Cympho.Finances.unpriceable_runtime_message(info)

  defp format_preflight_error({:workspace_unavailable, cwd}),
    do: "workspace cwd is unavailable: #{cwd}"

  defp format_preflight_error({:workspace_error, :local_repo_source_not_allowed}),
    do: "workspace setup failed: " <> Cympho.Workspace.local_repo_source_not_allowed_message()

  defp format_preflight_error({:workspace_error, reason}),
    do: "workspace setup failed: #{inspect(reason)}"

  defp format_preflight_error({:adapter_model_mismatch, message}), do: message

  defp format_preflight_error(:company_paused), do: "company is paused"

  defp format_preflight_error(:company_mismatch),
    do: "issue and agent belong to different companies"

  defp format_preflight_error(reason), do: inspect(reason)

  # Adapter failure counter is persisted on the agent row so the cap survives
  # process / node restarts. Race-safe via atomic SQL increment.

  defp finalize_agent_after_completed_turn(_issue, agent_id, :ok) do
    reset_no_progress_failure(agent_id)
    set_agent_idle(agent_id)
  end

  defp finalize_agent_after_completed_turn(issue, agent_id, {:error, reason}) do
    if AgentActions.retriable_contract_error?(reason) do
      case record_no_progress_failure(agent_id) do
        {:ok, _count} ->
          # Keep assignment: fail_run already released checkout to :todo while
          # preserving assignee so the agent can self-correct on the next wake.
          set_agent_idle(agent_id)

        {:tripped, failure_count, :kept} ->
          park_issue_for_repeated_contract_failure(issue, agent_id, failure_count, reason)
          # The parked task leaves this agent; its own wakes on it would never be read.
          consume_pending_wakes(agent_id, issue.id)

          create_system_comment(
            issue,
            "No-progress circuit breaker paused this agent after #{failure_count} consecutive " <>
              "no-progress turns and kept its queue and wakes for the hands-off run. " <>
              "The agent kept producing non-resolving work; fix its instructions, runtime " <>
              "profile, or model choice, then resume it."
          )

        {:tripped, failure_count, cancelled_wakes} ->
          park_issue_for_repeated_contract_failure(issue, agent_id, failure_count, reason)

          create_system_comment(
            issue,
            "No-progress circuit breaker paused this agent after #{failure_count} consecutive " <>
              "no-progress turns and cancelled #{cancelled_wakes} queued " <>
              "#{pluralize(cancelled_wakes, "wake")}. The agent kept producing non-resolving " <>
              "work; fix its instructions, runtime profile, or model choice, then resume it."
          )

        {:failed_to_trip, failure_count} ->
          create_system_comment(
            issue,
            "No-progress circuit breaker reached #{failure_count} consecutive no-progress " <>
              "turns, but Cympho could not pause the agent automatically. The agent was left " <>
              "in error state for operator repair."
          )
      end
    else
      set_agent_idle(agent_id)
    end
  end

  defp reset_no_progress_failure(agent_id) do
    from(a in Cympho.Agents.Agent, where: a.id == ^agent_id)
    |> Cympho.Repo.update_all(set: [no_progress_failure_count: 0])

    :ok
  end

  defp record_no_progress_failure(agent_id) do
    from(a in Cympho.Agents.Agent, where: a.id == ^agent_id)
    |> Cympho.Repo.update_all(inc: [no_progress_failure_count: 1])

    new_count =
      Cympho.Repo.one(
        from(a in Cympho.Agents.Agent,
          where: a.id == ^agent_id,
          select: a.no_progress_failure_count
        )
      ) || 0

    if new_count >= @no_progress_circuit_breaker_threshold do
      case pause_agent_for_no_progress_circuit_breaker(agent_id, new_count) do
        {:ok, cancelled_wakes} -> {:tripped, new_count, cancelled_wakes}
        :error -> {:failed_to_trip, new_count}
      end
    else
      {:ok, new_count}
    end
  end

  defp pause_agent_for_no_progress_circuit_breaker(agent_id, failure_count) do
    reason =
      "No-progress circuit breaker paused this agent after #{failure_count} consecutive " <>
        "no-progress turns. Fix its instructions, runtime profile, or model choice, then " <>
        "resume the agent."

    keep_queue? = goal_run_running_for_agent?(agent_id)

    wake_outcome =
      if keep_queue? do
        :kept
      else
        case Cympho.Wakes.cancel_agent_wakes(agent_id, reason) do
          {:ok, count} -> count
        end
      end

    case Agents.pause_agent(agent_id, reason, rehome?: not keep_queue?) do
      {:ok, _agent} ->
        reset_no_progress_failure(agent_id)
        {:ok, wake_outcome}

      {:error, error} ->
        Logger.warning(
          "[Orchestrator] Failed to pause agent after no-progress circuit breaker trip",
          component: "orchestrator",
          agent_id: agent_id,
          reason: inspect(error)
        )

        set_agent_error(agent_id)
        :error
    end
  end

  defp reset_adapter_failure(agent_id) do
    from(a in Cympho.Agents.Agent, where: a.id == ^agent_id)
    |> Cympho.Repo.update_all(set: [adapter_failure_count: 0])

    :ok
  end

  defp record_adapter_failure(agent_id) do
    from(a in Cympho.Agents.Agent, where: a.id == ^agent_id)
    |> Cympho.Repo.update_all(inc: [adapter_failure_count: 1])

    new_count =
      Cympho.Repo.one(
        from(a in Cympho.Agents.Agent,
          where: a.id == ^agent_id,
          select: a.adapter_failure_count
        )
      ) || 0

    if new_count >= @adapter_failure_circuit_breaker_threshold do
      case pause_agent_for_adapter_circuit_breaker(agent_id, new_count) do
        :ok -> {:tripped, new_count}
        :error -> {:failed_to_trip, new_count}
      end
    else
      {:ok, new_count}
    end
  end

  defp pause_agent_for_adapter_circuit_breaker(agent_id, failure_count) do
    reason =
      "Adapter circuit breaker paused this agent after #{failure_count} consecutive adapter " <>
        "resolution failures. Fix the runtime/provider configuration, then resume the agent."

    keep_queue? = goal_run_running_for_agent?(agent_id)

    case Agents.pause_agent(agent_id, reason, rehome?: not keep_queue?) do
      {:ok, _agent} ->
        reset_adapter_failure(agent_id)
        :ok

      {:error, error} ->
        Logger.warning("[Orchestrator] Failed to pause agent after adapter circuit breaker trip",
          component: "orchestrator",
          agent_id: agent_id,
          reason: inspect(error)
        )

        set_agent_error(agent_id)
        :error
    end
  end

  # Hands-off goal runs (spec 5.7). These read the company's running run; a
  # company with no run takes none of the run paths.
  defp goal_run_running?(company_id) when is_binary(company_id),
    do: not is_nil(Cympho.GoalRuns.running_run(company_id))

  defp goal_run_running?(_company_id), do: false

  defp goal_run_running_for_agent?(agent_id) do
    case safe_get_agent(agent_id) do
      {:ok, %{company_id: company_id}} -> goal_run_running?(company_id)
      _ -> false
    end
  end

  defp goal_run_task?(%Issue{goal_id: goal_id, company_id: company_id})
       when is_binary(goal_id) and is_binary(company_id) do
    match?(%{goal_id: ^goal_id}, Cympho.GoalRuns.running_run(company_id))
  end

  defp goal_run_task?(_issue), do: false

  # The caller checked ownership. fail_run/3 normally did the only release needed.
  defp goal_run_release_for_provider(%Issue{
         status: :todo,
         checkout_run_id: nil,
         checked_out_at: nil
       }),
       do: :ok

  # CAS checkout clear only (D8): sets todo, clears checkout, keeps assignee,
  # and refuses to clobber a raced ownership change on conflict.
  defp goal_run_release_for_provider(%Issue{} = latest) do
    case Issues.clear_checkout_lock(latest, :todo) do
      {:ok, _issue} ->
        :ok

      {:error, error} ->
        Logger.warning("[Orchestrator] could not release goal task after provider failure",
          issue_id: latest.id,
          company_id: latest.company_id,
          component: "goal_runs",
          error: inspect(error)
        )
    end
  end

  # Only block the observed goal's task, still owned at the issue lock.
  defp goal_run_block_if_owned(%__MODULE__{} = session, %Issue{} = latest, block_reason) do
    issue_id = latest.id

    result =
      Cympho.Repo.transaction(fn ->
        query = from(i in Issue, where: i.id == ^issue_id, lock: "FOR UPDATE")

        case Cympho.Repo.one(query) do
          %Issue{} = current ->
            cond do
              not session_owns_exact_checkout?(current, session) ->
                {:skipped, current}

              current.goal_id != latest.goal_id ->
                {:release, current}

              true ->
                case Issues.update_issue(current, %{
                       status: :blocked,
                       assignee_id: nil,
                       checkout_run_id: nil,
                       checked_out_at: nil
                     }) do
                  {:ok, blocked} -> {:blocked, blocked}
                  {:error, reason} -> Cympho.Repo.rollback(reason)
                end
            end

          nil ->
            :not_found
        end
      end)

    case result do
      {:ok, {:blocked, blocked}} ->
        create_system_comment(blocked, block_reason)

      {:ok, {:release, current}} ->
        {:release, current}

      {:ok, {:skipped, current}} ->
        _ = maybe_clear_session_owned_checkout(session, current)

        Logger.info(
          "[Orchestrator] finish_retriable_no_work_session skipped block — " <>
            "ownership already moved",
          issue_id: issue_id,
          agent_id: session.agent_id,
          current_assignee_id: current.assignee_id,
          current_status: current.status,
          checkout_run_id: current.checkout_run_id,
          company_id: current.company_id,
          component: "goal_runs"
        )

      {:ok, :not_found} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[Orchestrator] Failed to block goal task",
          issue_id: issue_id,
          agent_id: session.agent_id,
          company_id: session.issue.company_id,
          component: "goal_runs",
          reason: inspect(reason)
        )

        :ok
    end
  end

  # The task's newest agent runs all failed, none a provider failure (those
  # wait out the provider instead, Task 5.9).
  defp goal_run_failed_streak?(issue_id) do
    runs =
      from(r in HeartbeatEngine.Run,
        where: r.issue_id == ^issue_id,
        order_by: [
          desc_nulls_last: r.creation_ordinal,
          desc: r.inserted_at,
          desc_nulls_last: r.started_at,
          desc_nulls_last: r.completed_at,
          desc: r.id
        ],
        limit: @goal_run_failed_runs_to_block,
        select: {r.status, r.run_metadata}
      )
      |> Cympho.Repo.all()

    length(runs) == @goal_run_failed_runs_to_block and
      Enum.all?(runs, fn {status, metadata} ->
        status == "failed" and not goal_run_provider_category?(metadata)
      end)
  end

  defp goal_run_provider_category?(%{"adapter_error" => %{"category" => category}}),
    do: category in ~w(quota_exceeded rate_limited provider_unavailable)

  defp goal_run_provider_category?(_metadata), do: false

  defp start_engine_run(%__MODULE__{run_id: nil}, _resolved_metadata), do: :ok

  defp start_engine_run(%__MODULE__{run_id: run_id}, resolved_metadata) do
    with {:ok, run} <- HeartbeatEngine.get_run(run_id),
         :ok <- record_resolved_runtime(run, resolved_metadata) do
      case HeartbeatEngine.start_run(run) do
        :ok ->
          :ok

        {:ok, _started_run} ->
          :ok

        {:error, reason} ->
          Logger.warning("[Orchestrator] engine run did not start; adapter dispatch aborted",
            component: "orchestrator",
            agent_id: Map.get(run, :agent_id),
            issue_id: Map.get(run, :issue_id),
            run_id: Map.get(run, :id),
            error: inspect(reason)
          )

          {:error, reason}

        other ->
          Logger.warning("[Orchestrator] engine run returned an unexpected start result",
            component: "orchestrator",
            run_id: Map.get(run, :id),
            result: inspect(other)
          )

          {:error, {:unexpected_start_result, other}}
      end
    else
      {:error, reason} -> {:error, reason}
    end
  rescue
    e ->
      Logger.warning("[Orchestrator] Failed to start engine run: #{inspect(e)}")
      {:error, {:run_start_crashed, Exception.message(e)}}
  end

  defp record_resolved_runtime(_run, metadata) when map_size(metadata) == 0, do: :ok

  # A run must not bill before its price snapshot is on its row; the resolved
  # identity alone is provenance, so failing to record it does not stop a run.
  defp record_resolved_runtime(run, metadata) do
    case HeartbeatEngine.merge_run_metadata(run.id, metadata) do
      {:ok, _run} ->
        :ok

      {:error, reason} when is_map_key(metadata, "pricing") ->
        {:error, {:run_pricing_unrecorded, reason}}

      {:error, reason} ->
        Logger.warning("[Orchestrator] could not record the resolved runtime on the run",
          component: "orchestrator",
          run_id: run.id,
          error: inspect(reason)
        )

        :ok
    end
  end

  defp cancel_pending_engine_run(%__MODULE__{run_id: nil} = session) do
    _ = Issues.release_unbound_checkout(session.issue, :todo)
    :ok
  end

  defp cancel_pending_engine_run(%__MODULE__{run_id: run_id} = session) do
    with {:ok, %{status: "pending"} = run} <- HeartbeatEngine.get_run(run_id) do
      case HeartbeatEngine.cancel_run(run) do
        {:ok, _cancelled_run} ->
          :ok

        {:error, {:invalid_status, _status}} ->
          _ =
            Issues.clear_checkout_lock_for_run(session.issue.id, session.agent_id, run_id, :todo)

          _ = Issues.release_unbound_checkout(session.issue, :todo)
          :ok

        {:error, reason} ->
          Logger.warning("[Orchestrator] failed to cancel an unstarted engine run",
            run_id: run_id,
            error: inspect(reason)
          )

          _ =
            Issues.clear_checkout_lock_for_run(session.issue.id, session.agent_id, run_id, :todo)

          _ = Issues.release_unbound_checkout(session.issue, :todo)
          :ok
      end
    else
      _ ->
        _ = Issues.clear_checkout_lock_for_run(session.issue.id, session.agent_id, run_id, :todo)
        _ = Issues.release_unbound_checkout(session.issue, :todo)
        :ok
    end
  rescue
    error ->
      Logger.warning("[Orchestrator] failed to inspect an unstarted engine run",
        run_id: run_id,
        error: Exception.message(error)
      )

      _ = Issues.clear_checkout_lock_for_run(session.issue.id, session.agent_id, run_id, :todo)
      _ = Issues.release_unbound_checkout(session.issue, :todo)
      :ok
  end

  defp complete_engine_run(%__MODULE__{run_id: nil}, _result), do: :ok

  defp complete_engine_run(%__MODULE__{run_id: run_id}, result) do
    try do
      {:ok, run} = HeartbeatEngine.get_run(run_id)
      attrs = extract_run_attrs(result)

      case HeartbeatEngine.complete_run(run, attrs) do
        # Cancelled or failed by an owner/watchdog before the turn reported.
        {:error, {:invalid_status, _status}} -> HeartbeatEngine.record_late_usage(run, attrs)
        other -> other
      end
    rescue
      e ->
        Logger.warning("[Orchestrator] Failed to complete engine run: #{inspect(e)}")
    end
  end

  defp fail_engine_run(session, reason, usage_attrs \\ %{})

  defp fail_engine_run(%__MODULE__{run_id: nil}, _reason, _usage_attrs), do: :ok

  defp fail_engine_run(%__MODULE__{run_id: run_id}, reason, usage_attrs) do
    try do
      {:ok, run} = HeartbeatEngine.get_run(run_id)

      case HeartbeatEngine.fail_run(run, reason, usage_attrs) do
        {:error, {:invalid_status, _status}} ->
          HeartbeatEngine.record_late_usage(run, usage_attrs)

        other ->
          other
      end
    rescue
      e ->
        Logger.warning("[Orchestrator] Failed to fail engine run: #{inspect(e)}")
    end
  end

  defp finalize_engine_run_for_action_result(%__MODULE__{} = session, result, :ok) do
    complete_engine_run(session, result)
  end

  defp finalize_engine_run_for_action_result(%__MODULE__{} = session, result, {:error, reason}) do
    fail_engine_run(session, {:agent_action_failed, reason}, extract_run_attrs(result))
  end

  defp record_heartbeat(%__MODULE__{run_id: nil}), do: :ok

  defp record_heartbeat(%__MODULE__{run_id: run_id}) do
    try do
      {:ok, run} = HeartbeatEngine.get_run(run_id)
      HeartbeatEngine.record_heartbeat(run)
    rescue
      _ -> :ok
    end
  end

  # The claude CLI json envelope reports usage as snake_case `usage` (with
  # cache_* token fields) plus per-model `modelUsage` (camelCase, carrying
  # `costUSD`), and cost as `total_cost_usd`. Read all shapes — without this
  # every run recorded $0 and budgets never saw real spend.
  @doc false
  def extract_run_attrs(result) when is_map(result) do
    usage = result["usage"] || %{}
    model_usage = (result["modelUsage"] || %{}) |> Map.values()

    input_tokens =
      case sum_fields(usage, ~w(input_tokens cache_creation_input_tokens cache_read_input_tokens)) do
        0 ->
          case usage["prompt_tokens"] do
            n when is_integer(n) and n >= 0 ->
              n

            _ ->
              sum_over(model_usage, ~w(inputTokens cacheCreationInputTokens cacheReadInputTokens))
          end

        n ->
          n
      end

    output_tokens =
      case usage["output_tokens"] do
        n when is_integer(n) and n >= 0 ->
          n

        _ ->
          case usage["completion_tokens"] do
            n when is_integer(n) and n >= 0 -> n
            _ -> sum_over(model_usage, ~w(outputTokens))
          end
      end

    # Cache reads are priced apart from fresh input; they are already counted
    # in input_tokens (Codex and OpenAI report them as a subset of input).
    cached_input_tokens =
      case sum_fields(usage, ~w(cached_input_tokens cache_read_input_tokens)) do
        0 -> sum_over(model_usage, ~w(cacheReadInputTokens))
        n -> n
      end

    envelope_cost =
      parse_cost(result["total_cost_usd"] || result["cost_usd"] || usage["cost_usd"])

    model_costs = model_usage |> Enum.map(&parse_cost(&1["costUSD"])) |> Enum.reject(&is_nil/1)

    # nil means no cost was reported, which is not the same as a reported zero.
    cost =
      if (is_nil(envelope_cost) or Decimal.eq?(envelope_cost, 0)) and model_costs != [] do
        Enum.reduce(model_costs, Decimal.new("0"), &Decimal.add/2)
      else
        envelope_cost
      end

    %{
      input_tokens: input_tokens,
      output_tokens: output_tokens,
      cached_input_tokens: cached_input_tokens,
      cost_usd: cost
    }
  end

  def extract_run_attrs(_), do: %{input_tokens: 0, output_tokens: 0, cost_usd: nil}

  # Used on the crash path, where a malformed result must not raise again.
  defp safe_run_attrs(result) do
    extract_run_attrs(result)
  rescue
    _ -> %{}
  end

  defp sum_fields(map, fields) do
    Enum.reduce(fields, 0, fn field, acc ->
      case map[field] do
        n when is_integer(n) -> acc + n
        _ -> acc
      end
    end)
  end

  defp sum_over(maps, fields) do
    Enum.reduce(maps, 0, fn map, acc -> acc + sum_fields(map, fields) end)
  end

  defp parse_cost(nil), do: nil
  defp parse_cost(val) when is_binary(val), do: Decimal.new(val)
  defp parse_cost(val) when is_float(val), do: Decimal.from_float(val)
  defp parse_cost(val), do: Decimal.new("#{val}")

  defp session_adapter_name(%__MODULE__{run_id: run_id}) when not is_nil(run_id) do
    case HeartbeatEngine.get_run(run_id) do
      {:ok, run} -> run.adapter
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp session_adapter_name(_session), do: nil

  defp schedule_heartbeat_tick(%__MODULE__{} = session) do
    if is_reference(session.heartbeat_timer),
      do: Process.cancel_timer(session.heartbeat_timer)

    token = make_ref()
    timer = Process.send_after(self(), {:heartbeat_tick, token}, @heartbeat_tick_interval)
    %{session | heartbeat_timer: timer, heartbeat_token: token}
  end

  defp check_company_status(%__MODULE__{issue: %Issue{company_id: nil}}), do: :ok

  defp check_company_status(%__MODULE__{issue: %Issue{company_id: company_id}}) do
    case Cympho.Companies.get_company!(company_id) do
      %{status: "active"} -> :ok
      _ -> {:stop, :company_paused}
    end
  rescue
    Ecto.NoResultsError -> {:stop, :company_paused}
  end

  ## Private — original helpers

  # The claude CLI's `--output-format json` envelope carries the agent's text
  # in "result"; the Messages-API shape carries a "content" block list. Process
  # and other adapters may return "output" or atom-keyed maps. Falling
  # through to inspect/1 would escape the quotes/newlines inside the agent's
  # cympho-actions block, making it unparseable — so try structured text shapes first.
  defp extract_result_content(%{"result" => text}) when is_binary(text) and text != "" do
    text
  end

  defp extract_result_content(%{result: text}) when is_binary(text) and text != "" do
    text
  end

  defp extract_result_content(%{"output" => text}) when is_binary(text) and text != "" do
    text
  end

  defp extract_result_content(%{output: text}) when is_binary(text) and text != "" do
    text
  end

  defp extract_result_content(result) when is_map(result) do
    content = result["content"] || []

    texts =
      content
      |> Enum.filter(fn item -> item["type"] == "text" end)
      |> Enum.map(fn item -> item["text"] end)
      |> Enum.join("\n\n")

    if texts == "",
      do: inspect(result),
      else: texts
  end

  defp extract_result_content(_), do: "No content returned"

  defp handle_agent_actions(issue, agent_id, body, run_id) do
    case AgentActions.parse(body) do
      {:ok, actions} ->
        handle_parsed_agent_actions(issue, agent_id, body, actions, run_id)

      {:error, reason} ->
        # Parse/shape mistakes are retriable: leave a system note, keep
        # assignment, and fail the run so the agent can emit a valid block.
        create_system_comment(
          issue,
          "Agent response did not include a valid cympho-actions block: #{inspect(reason)}. " <>
            "Assignment is kept so you can retry with exactly one fenced cympho-actions JSON block."
        )

        {:error, reason}
    end
  end

  defp handle_parsed_agent_actions(issue, agent_id, body, actions, run_id) do
    case AgentActions.execute(issue, agent_id, actions, acting_run_id: run_id) do
      {:ok, result} ->
        maybe_create_completion_handoff_comment(issue, agent_id, body, actions, result)

        if AgentActions.unresolved_current_issue?(issue, agent_id) do
          # Comment-only / non-resolving batches are retriable contract failures.
          # Do not force-park or clear assignee — only N consecutive failures
          # (or a true block_issue wait) park with a structured blocker_packet.
          empty_run_seed? =
            Enum.any?(result.results, &match?(%{type: "seed_mission_issues", run_seed: true}, &1))

          unless empty_run_seed? do
            run =
              if result.issue.work_mode == :standard,
                do: Cympho.GoalRuns.running_run(issue.company_id)

            instruction =
              if run && is_binary(run.planning_issue_id) && run.planning_issue_id == issue.id do
                "End the turn with `seed_mission_issues` or `complete_goal`."
              else
                "Emit a resolving action: handoff, block_issue, submit_review, approve_issue, or swarm_worker_complete."
              end

            create_system_comment(
              issue,
              "Agent actions did not resolve the current issue. #{instruction} " <>
                "Assignment is kept so you can self-correct on the next turn."
            )
          end

          {:error, :unresolved_current_issue}
        else
          :ok
        end

      {:error, reason} ->
        handle_action_execution_failure(issue, reason)
    end
  end

  # Retriable action-contract errors (invalid blocker_kind, thin reasons,
  # quality gates, unauthorized role actions, …) already received a rejection
  # comment from AgentActions. Keep assignment + fail the run; do not force-block.
  # Non-retriable failures (cross-tenant, executor crash) still park for operators.
  defp handle_action_execution_failure(issue, reason) do
    if AgentActions.retriable_contract_error?(reason) do
      {:error, reason}
    else
      block_issue_with_comment(
        issue,
        "Agent cympho-actions block parsed, but action execution failed: #{inspect(reason)}"
      )

      {:error, reason}
    end
  end

  # After N consecutive retriable contract failures the circuit breaker pauses
  # the agent; also park the issue with a structured blocker_packet so owners
  # see a recoverable packet rather than a bare Blocked state.
  defp park_issue_for_repeated_contract_failure(issue, agent_id, failure_count, reason) do
    now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    attempted_fix =
      if match?({:result_error, _}, reason) do
        "See the turn output or the adapter error comment for the latest failed turn."
      else
        "Server rejection comments listed the contract repair; agent did not self-correct in time."
      end

    packet = %{
      "schema" => "cympho.blocker_packet.v1",
      "kind" => "other",
      "reason" =>
        "Paused after #{failure_count} consecutive no-progress turns: #{inspect(reason)}",
      "cause" =>
        "Agent produced #{failure_count} consecutive non-resolving or contract-invalid turns.",
      "attempted_fix" => attempted_fix,
      "needs" =>
        "Operator repair of agent instructions, runtime profile, or model choice; " <>
          "then resume the agent.",
      "current_state" =>
        "Agent paused by no-progress circuit breaker; issue parked for owner recovery.",
      "next_decision" =>
        "Fix the agent, resume it, and re-dispatch this issue — or reassign ownership.",
      "restart_packet" =>
        "After resume, re-read the latest system rejection comments " <>
          "and emit a valid resolving action.",
      "blocked_by_agent_id" => agent_id,
      "blocked_at" => now
    }

    case Issues.get_issue(issue.id) do
      {:ok, latest} when latest.status in [:done, :cancelled] ->
        :ok

      {:ok, latest} ->
        monitor =
          (latest.monitor_state || %{})
          |> Map.put("block_reason_kind", "other")
          |> Map.put("blocker_packet", packet)
          |> Map.put("no_progress_failure_count", failure_count)

        case Issues.update_issue(latest, %{
               status: :blocked,
               assignee_id: nil,
               checkout_run_id: nil,
               checked_out_at: nil,
               monitor_state: monitor
             }) do
          {:ok, _} ->
            :ok

          {:error, update_reason} ->
            Logger.warning(
              "[Orchestrator] Failed to park issue #{issue.id} after contract circuit trip: #{inspect(update_reason)}"
            )

            block_issue(latest)
        end

      {:error, _} ->
        block_issue(issue)
    end
  end

  defp maybe_queue_completion_contract_nudge(issue, agent_id, :ok) do
    with {:ok, issue} <- Issues.get_issue(issue.id),
         false <- issue.status in [:blocked, :cancelled, :done],
         {:ok, agent} <- Agents.get_agent(agent_id) do
      runs = HeartbeatEngine.list_runs_for_issue(issue.id)
      work_products = WorkProducts.list_work_products(issue.id)
      child_issues = Issues.list_child_issues(issue.id)

      blockers =
        issue
        |> IssueDigest.build(runs, work_products, child_issues)
        |> get_in([:review_readiness, :blockers])
        |> List.wrap()
        |> Enum.filter(&MapSet.member?(@completion_contract_blocker_keys, &1.key))

      agents = completion_contract_agents(issue, agent)

      case preferred_completion_nudge(issue, blockers, agents, child_issues, agent_id) do
        nil ->
          :ok

        nudge ->
          case ReviewNudges.execute(issue, nudge.key,
                 blockers: blockers,
                 agents: agents,
                 child_issues: child_issues
               ) do
            {:ok, _queued} ->
              :ok

            {:error, reason} ->
              Logger.warning(
                "[Orchestrator] Completion contract nudge failed for issue #{issue.id}: #{inspect(reason)}"
              )

              :ok
          end
      end
    else
      _ -> :ok
    end
  rescue
    exception ->
      Logger.warning(
        "[Orchestrator] Completion contract guard failed for issue #{issue.id}: #{Exception.message(exception)}"
      )

      :ok
  end

  defp maybe_queue_completion_contract_nudge(_issue, _agent_id, _action_result), do: :ok

  defp completion_contract_agents(issue, agent) do
    if issue.company_id do
      issue.company_id
      |> Agents.list_agents_by_company()
      |> case do
        [] -> [agent]
        agents -> agents
      end
    else
      [agent]
    end
  end

  defp preferred_completion_nudge(_issue, [], _agents, _child_issues, _agent_id), do: nil

  defp preferred_completion_nudge(issue, blockers, agents, child_issues, agent_id) do
    issue
    |> ReviewNudges.plan(blockers, agents: agents, child_issues: child_issues)
    |> Enum.reject(&(&1.queued? or not &1.enabled?))
    |> then(fn nudges ->
      Enum.find(nudges, &(&1.type == :delivery and &1.agent_id == agent_id)) ||
        Enum.find(nudges, &(&1.agent_id == agent_id)) ||
        Enum.find(nudges, &(&1.type == :delivery)) ||
        List.first(nudges)
    end)
  end

  defp maybe_create_completion_handoff_comment(issue, agent_id, body, actions, result) do
    cond do
      owner_visible_agent_note?(body) ->
        :ok

      Enum.any?(actions, &(&1["type"] == "comment")) ->
        :ok

      completion_body = generated_completion_comment(actions, result) ->
        create_agent_comment(issue, agent_id, completion_body)

      true ->
        :ok
    end
  end

  defp owner_visible_agent_note?(body) when is_binary(body) do
    Cympho.IssueDigest.comment_category(%{author_type: "agent", body: body}) != :routine
  end

  defp owner_visible_agent_note?(_body), do: false

  defp generated_completion_comment(actions, result) do
    types = Enum.map(actions, & &1["type"])

    cond do
      "attach_work_product" in types ->
        artifact_titles =
          actions
          |> Enum.filter(&(&1["type"] == "attach_work_product"))
          |> Enum.map(& &1["title"])
          |> Enum.reject(&(&1 in [nil, ""]))

        artifact_list =
          case artifact_titles do
            [] -> "attached work product evidence"
            titles -> Enum.join(titles, ", ")
          end

        issue_state =
          result
          |> Map.get(:issue, %{})
          |> Map.get(:status, :unknown)
          |> to_string()

        """
        [delivery] What happened: attached review evidence for this issue.
        Current state: issue is #{issue_state}; evidence is now available in work products.
        Evidence or verification: #{artifact_list}.
        Next decision: reviewer should inspect the artifact, then approve, request changes, or ask for more verification.
        """
        |> String.trim()

      true ->
        nil
    end
  end

  defp create_agent_comment(issue, agent_id, body) do
    case Comments.create_comment(%{
           body: Comments.cut_stored_body(body),
           author_type: "agent",
           author_id: agent_id,
           issue_id: issue.id
         }) do
      {:ok, _comment} ->
        :ok

      {:error, reason} ->
        Logger.warning("[Orchestrator] Failed to create agent comment: #{inspect(reason)}")
    end
  end

  defp create_system_comment(issue, body) do
    case Comments.create_comment(%{
           body: body,
           author_type: "system",
           author_id: "00000000-0000-0000-0000-000000000000",
           issue_id: issue.id
         }) do
      {:ok, _comment} ->
        :ok

      {:error, reason} ->
        Logger.warning("[Orchestrator] Failed to create system comment: #{inspect(reason)}")
    end
  end

  defp block_issue_with_comment(issue, reason) do
    _ =
      Comments.create_comment(%{
        body: reason,
        author_type: "system",
        author_id: "00000000-0000-0000-0000-000000000000",
        issue_id: issue.id
      })

    block_issue(issue)
  end

  @block_issue_attempts 3

  defp block_issue(issue, attempts_left \\ @block_issue_attempts)

  defp block_issue(%Issue{id: issue_id}, 0) do
    Logger.warning(
      "[Orchestrator] Gave up blocking issue #{issue_id} after #{@block_issue_attempts} stale-entry retries"
    )

    :ok
  end

  defp block_issue(%Issue{} = issue, attempts_left) do
    case Issues.get_issue(issue.id) do
      {:ok, latest_issue} ->
        do_block_issue(latest_issue, attempts_left)

      {:error, reason} ->
        Logger.warning(
          "[Orchestrator] Could not reload issue #{issue.id} before blocking: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp block_issue(issue, _attempts_left) do
    Issues.transition_issue(issue, :blocked)
  end

  defp do_block_issue(%Issue{} = issue, attempts_left) do
    case Issues.update_issue(issue, %{
           status: :blocked,
           assignee_id: nil,
           checkout_run_id: nil,
           checked_out_at: nil
         }) do
      {:ok, _updated} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[Orchestrator] Falling back to blocked transition for issue #{issue.id}: #{inspect(reason)}"
        )

        case Issues.transition_issue(issue, :blocked) do
          {:ok, _updated} ->
            :ok

          {:error, transition_reason} ->
            Logger.warning(
              "[Orchestrator] Failed to block issue #{issue.id}: #{inspect(transition_reason)}"
            )

            :ok
        end
    end
  rescue
    Ecto.StaleEntryError ->
      # Concurrent write bumped lock_version between our reload and update.
      # Refetch and retry (bounded) instead of leaving the issue un-parked.
      Logger.warning("[Orchestrator] Issue #{issue.id} changed while blocking, retrying")
      block_issue(%Issue{id: issue.id}, attempts_left - 1)
  end

  defp set_agent_idle(agent_id) do
    case safe_get_agent(agent_id) do
      {:ok, %{status: status}} when status in [:paused, :terminated, :pending_approval] ->
        # An operator (or a circuit breaker) parked this agent mid-run;
        # finishing the session must not silently resurrect it. Still stamp
        # liveness so the roster does not show Never after a real run.
        _ = Agents.touch_heartbeat(agent_id)
        :ok

      {:ok, agent} ->
        # Status transition stamps last_heartbeat_at so complete/fail runs
        # clear roster "Never" without relying on PATCH /status.
        Agents.update_agent_status(agent, %{status: :idle})

      {:error, _} ->
        :error
    end
  end

  defp set_agent_error(agent_id) do
    case safe_get_agent(agent_id) do
      {:ok, agent} ->
        Agents.update_agent_status(agent, %{status: :error})

      {:error, _} ->
        :error
    end
  end

  defp handle_adapter_error(session, {:unknown_adapter, adapter_type}) do
    issue = session.issue
    agent_id = session.agent_id

    error_body =
      Error.comment({:unknown_adapter, adapter_type}, adapter: session_adapter_name(session))

    fail_engine_run(session, {:unknown_adapter, adapter_type})

    create_agent_comment(issue, agent_id, error_body)
    release_issue_after_adapter_error(issue)
    set_agent_idle(agent_id)

    {:stop, :normal, session}
  end

  defp handle_adapter_error(session, reason) do
    issue = session.issue
    agent_id = session.agent_id

    Logger.error(
      "[Orchestrator] Adapter resolution failed for issue #{issue.id}: #{inspect(reason)}"
    )

    error_body = Error.comment(reason, adapter: session_adapter_name(session))

    circuit_breaker =
      if reason == :no_adapter_available or match?({:no_adapter_available, _}, reason) do
        record_adapter_failure(agent_id)
      else
        :not_applicable
      end

    fail_engine_run(session, reason)

    create_agent_comment(issue, agent_id, error_body)
    release_issue_after_adapter_error(issue)

    case circuit_breaker do
      {:tripped, failure_count} ->
        create_system_comment(
          issue,
          "Adapter circuit breaker paused this agent after #{failure_count} consecutive adapter resolution failures. Fix the runtime/provider configuration, then resume the agent."
        )

      {:failed_to_trip, failure_count} ->
        create_system_comment(
          issue,
          "Adapter circuit breaker reached #{failure_count} consecutive adapter resolution failures, but Cympho could not pause the agent automatically. The agent was left in error state for operator repair."
        )

      _ ->
        set_agent_idle(agent_id)
    end

    {:stop, :normal, session}
  end

  defp release_issue_after_adapter_error(%Issue{} = issue) do
    _ =
      Cympho.Workspaces.cancel_and_release_for_issue(issue, %{
        reason: "orchestrator_adapter_error",
        company_id: issue.company_id
      })

    case Issues.force_release_issue(issue, :todo) do
      {:ok, _updated} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[Orchestrator] Failed to release issue after adapter error: #{inspect(reason)}"
        )
    end
  end

  defp release_issue_after_adapter_error(issue) do
    _ =
      Cympho.Workspaces.cancel_and_release_for_issue(issue, %{
        reason: "orchestrator_adapter_error"
      })

    Issues.transition_issue(issue, :todo)
  end

  defp process_tool_results(result, tool_traces) when is_map(result) do
    content = result["content"] || []

    Enum.reduce(content, tool_traces, fn item, acc_traces ->
      if item["type"] == "tool_result" do
        tool_use_id = item["tool_use_id"]
        result_content = item["content"] || ""
        is_error = item["is_error"] || false

        # Find and update the corresponding trace
        case Map.get(acc_traces, tool_use_id) do
          nil ->
            Logger.warning("[Orchestrator] No trace found for tool_result: #{tool_use_id}")
            acc_traces

          trace_id ->
            update_trace_with_result(trace_id, result_content, is_error, acc_traces)
        end
      else
        acc_traces
      end
    end)
  end

  defp process_tool_results(_result, tool_traces), do: tool_traces

  defp update_trace_with_result(trace_id, result_content, is_error, tool_traces) do
    case Cympho.ToolCallTraces.get_tool_call_trace(trace_id) do
      {:ok, trace} ->
        status = if is_error, do: "error", else: "success"

        case Cympho.ToolCallTraces.update_tool_call_trace_status(trace, status, result_content) do
          {:ok, _updated_trace} ->
            Logger.info(
              "[Orchestrator] Updated tool call trace: #{trace_id} with status: #{status}"
            )

            # Emit telemetry for tool completion
            :telemetry.execute(
              [:cympho, :tool, :complete],
              %{count: 1},
              %{
                tool_name: trace.tool_name,
                company_id: trace.company_id,
                agent_id: trace.agent_id,
                issue_id: trace.issue_id,
                trace_id: trace_id,
                status: status,
                duration_ms: DateTime.diff(DateTime.utc_now(), trace.occurred_at, :millisecond)
              }
            )

            # Remove from pending traces map since it's now completed
            tool_use_id = Enum.find_value(tool_traces, fn {k, v} -> if v == trace_id, do: k end)
            Map.delete(tool_traces, tool_use_id)

          {:error, reason} ->
            Logger.warning("[Orchestrator] Failed to update tool call trace: #{inspect(reason)}")
            tool_traces
        end

      {:error, :not_found} ->
        Logger.warning("[Orchestrator] Trace not found: #{trace_id}")
        tool_traces
    end
  end

  defp mark_pending_traces_as_errored(tool_traces, reason) do
    Enum.each(tool_traces, fn {_tool_use_id, trace_id} ->
      case Cympho.ToolCallTraces.get_tool_call_trace(trace_id) do
        {:ok, trace} ->
          status =
            if reason in [:stall_timeout, :max_run_timeout, :timeout],
              do: "timeout",
              else: "error"

          error_message = "Session error: #{inspect(reason)}"

          case Cympho.ToolCallTraces.update_tool_call_trace_status(trace, status, error_message) do
            {:ok, _updated_trace} ->
              Logger.info("[Orchestrator] Marked pending tool call trace as errored: #{trace_id}")

            {:error, update_reason} ->
              Logger.warning(
                "[Orchestrator] Failed to update errored tool call trace: #{inspect(update_reason)}"
              )
          end

        {:error, :not_found} ->
          Logger.warning("[Orchestrator] Trace not found for error marking: #{trace_id}")
      end
    end)
  end

  defp capture_tool_call(tool_call, issue, agent_id, tool_traces, run_id, extra_attrs \\ %{}) do
    try do
      attrs =
        Map.merge(
          %{
            trace_type: "tool_invocation",
            tool_name: tool_call["name"],
            tool_arguments: tool_call["input"] || %{},
            status: "pending",
            company_id: issue.company_id,
            agent_id: agent_id,
            issue_id: issue.id,
            run_id: run_id,
            actor_type: "agent",
            actor_id: agent_id,
            occurred_at: DateTime.utc_now()
          },
          extra_attrs
        )

      case Cympho.ToolCallTraces.create_tool_call_trace(attrs) do
        {:ok, trace} ->
          Logger.info("[Orchestrator] Captured tool call trace: #{trace.tool_name}")

          :telemetry.execute(
            [:cympho, :tool, :call],
            %{count: 1},
            %{
              tool_name: tool_call["name"],
              company_id: issue.company_id,
              agent_id: agent_id,
              issue_id: issue.id,
              run_id: run_id,
              trace_id: trace.id
            }
          )

          # Store tool_use_id -> trace_id mapping for async result updates
          tool_use_id = tool_call["id"]
          updated_tool_traces = Map.put(tool_traces, tool_use_id, trace.id)

          {updated_tool_traces, trace.id}

        {:error, reason} ->
          Logger.warning("[Orchestrator] Failed to capture tool call trace: #{inspect(reason)}")
          {tool_traces, nil}
      end
    rescue
      e ->
        Logger.error("[Orchestrator] Error capturing tool call: #{inspect(e)}")
        {tool_traces, nil}
    end
  end

  defp blank_to_nil(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp blank_to_nil(_value), do: nil
end
