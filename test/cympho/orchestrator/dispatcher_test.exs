defmodule Cympho.Orchestrator.DispatcherTest do
  use ExUnit.Case, async: false

  import Cympho.WaitHelpers

  alias Cympho.Orchestrator.Dispatcher
  alias Cympho.Orchestrator.Dispatcher.State
  alias Cympho.Issues.Issue

  setup do
    # Ensure registries are started (they may already be started by the app supervisor)
    for {name, keys} <- [
          {Cympho.OrchestratorRegistry, :unique},
          {Cympho.AgentHeartbeat.Registry, :unique}
        ] do
      unless Process.whereis(name) do
        start_supervised!({Registry, keys: keys, name: name})
      end
    end

    :ok
  end

  describe "State struct" do
    test "new/0 creates empty running_issue_ids and retry_attempts" do
      state = State.new()
      assert state.running_issue_ids == MapSet.new()
      assert state.retry_attempts == %{}
    end
  end

  describe "handle_info(:session_ended, ...)" do
    @tag :capture_log
    test "removes issue_id from running set" do
      # Dispatcher may already be started by app supervisor - use it directly
      ensure_dispatcher_running()
      send(Dispatcher, {:session_ended, "any-issue-id", :normal})
      # Dispatcher.state() is a GenServer call, so it returns only after the
      # :session_ended message has been handled — no sleep needed.
      state = Dispatcher.state()
      refute MapSet.member?(state.running_issue_ids, "any-issue-id")
    end

    @tag :capture_log
    test "a stale company-stop completion cannot erase a live worker fence" do
      ensure_dispatcher_running()
      issue_id = Ecto.UUID.generate()
      session_id = make_ref()

      worker =
        Cympho.AdapterSessions.spawn_registered(
          session_id,
          [runtime_issue_id: issue_id],
          fn -> Process.sleep(:infinity) end
        )

      :sys.replace_state(Process.whereis(Dispatcher), fn %State{} = state ->
        %{state | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id)}
      end)

      send(Dispatcher, {:company_stop_finished, [issue_id]})
      assert MapSet.member?(Dispatcher.state().running_issue_ids, issue_id)

      Process.exit(worker, :kill)
    end

    @tag :capture_log
    test "a dead stale orchestrator registry row cannot hide a live worker" do
      ensure_dispatcher_running()
      issue_id = Ecto.UUID.generate()
      parent = self()

      worker =
        Cympho.AdapterSessions.spawn_registered(
          make_ref(),
          [runtime_issue_id: issue_id],
          fn -> Process.sleep(:infinity) end
        )

      stale =
        spawn(fn ->
          {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, issue_id, nil)
          send(parent, {:stale_registered, self()})
          Process.sleep(:infinity)
        end)

      assert_receive {:stale_registered, ^stale}, 1_000
      pid_partition = Module.concat(Cympho.OrchestratorRegistry, "PIDPartition0")
      :sys.suspend(pid_partition)

      try do
        Process.exit(stale, :kill)
        wait_until(fn -> refute Process.alive?(stale) end)
        assert Cympho.Orchestrator.whereis(issue_id) == stale

        :sys.replace_state(Process.whereis(Dispatcher), fn %State{} = state ->
          %{state | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id)}
        end)

        send(Dispatcher, {:session_ended, issue_id, :normal})
        assert MapSet.member?(Dispatcher.state().running_issue_ids, issue_id)
      after
        :sys.resume(pid_partition)
        Process.exit(worker, :kill)
      end
    end

    @tag :capture_log
    test "a stale session_ended event cannot erase a successor fence" do
      ensure_dispatcher_running()
      issue_id = Ecto.UUID.generate()
      successor = start_registered_orchestrator(issue_id)

      :sys.replace_state(Process.whereis(Dispatcher), fn %State{} = state ->
        %{state | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id)}
      end)

      send(Dispatcher, {:session_ended, issue_id, :normal})
      assert MapSet.member?(Dispatcher.state().running_issue_ids, issue_id)

      stop_registered_orchestrator(successor, issue_id)
    end
  end

  describe "start_link/1" do
    @tag :capture_log
    test "starts linked to calling process" do
      pid = Process.whereis(Dispatcher)
      assert is_pid(pid)
      assert is_pid(pid)
      assert Process.alive?(pid)
    end
  end

  describe "backoff_ms_for_attempt/1" do
    test "monotonically increases for the first few attempts" do
      assert Dispatcher.backoff_ms_for_attempt(0) <= Dispatcher.backoff_ms_for_attempt(1)
      assert Dispatcher.backoff_ms_for_attempt(1) <= Dispatcher.backoff_ms_for_attempt(2)
      assert Dispatcher.backoff_ms_for_attempt(2) <= Dispatcher.backoff_ms_for_attempt(3)
    end

    test "is capped — large attempt counts don't push retries into hours" do
      # Attempt 100 would naively be base * 2^100 ms (vastly more than years).
      # Confirm we top out at the same value as a much-smaller attempt count.
      capped = Dispatcher.backoff_ms_for_attempt(50)
      really_capped = Dispatcher.backoff_ms_for_attempt(500)
      assert capped == really_capped

      # Cap should be at most an hour — the configured @max_backoff_ms is 10
      # minutes by default. Use a generous bound to avoid coupling the test
      # to the exact constant.
      assert capped <= 3_600_000
    end
  end

  describe "record_dispatch_failure/3 retry bookkeeping" do
    test "tuple reasons do not crash retry bookkeeping" do
      issue = %Issue{id: Ecto.UUID.generate(), company_id: nil}

      # `{:preflight_failed, reason}` used to be string-interpolated and
      # raised Protocol.UndefinedError, taking the whole dispatcher down.
      state =
        Dispatcher.record_dispatch_failure(
          issue,
          State.new(),
          {:preflight_failed, {:workspace_error, :enoent}}
        )

      assert %{attempts: 1} = state.retry_attempts[issue.id]
    end

    test "attempts cap at max instead of abandoning the issue" do
      issue = %Issue{id: Ecto.UUID.generate(), company_id: nil}

      state =
        Enum.reduce(1..10, State.new(), fn _n, state ->
          Dispatcher.record_dispatch_failure(issue, state, :no_agent)
        end)

      entry = state.retry_attempts[issue.id]

      # The entry survives past max retries (still tracked, still backing
      # off at the cap) rather than being dropped — dropping it meant the
      # issue was retried on EVERY poll with an error log each time.
      assert entry.attempts == 5
      assert entry.next_retry_at > :os.system_time(:millisecond)
    end
  end

  describe "orchestrator DOWN handling" do
    test "explicit stop dominates crash across all cleanup monitors for an issue" do
      issue_id = Ecto.UUID.generate()
      old_worker = spawn(fn -> Process.sleep(:infinity) end)
      stop_worker = spawn(fn -> Process.sleep(:infinity) end)
      old_ref = Process.monitor(old_worker)

      state = %{
        State.new()
        | monitors: %{old_ref => {:adapter_cleanup, issue_id, :old_crash, :crash}},
          running_issue_ids: MapSet.new([issue_id])
      }

      assert {:noreply, state} =
               Dispatcher.handle_info(
                 {:defer_adapter_cleanup, issue_id, stop_worker, :operator_stop},
                 state
               )

      cleanup_entries =
        Enum.filter(state.monitors, fn
          {_ref, {:adapter_cleanup, ^issue_id, _reason, _action}} -> true
          _ -> false
        end)

      assert length(cleanup_entries) == 2

      assert Enum.all?(cleanup_entries, fn
               {_ref, {:adapter_cleanup, ^issue_id, :operator_stop, :stop}} -> true
               _ -> false
             end)

      Process.exit(old_worker, :kill)
      Process.exit(stop_worker, :kill)
    end

    @tag :capture_log
    test "an old controller DOWN cannot erase a registered successor fence" do
      ensure_dispatcher_running()
      issue_id = Ecto.UUID.generate()
      successor = start_registered_orchestrator(issue_id)
      old_controller = spawn(fn -> Process.sleep(:infinity) end)

      :sys.replace_state(Process.whereis(Dispatcher), fn %State{} = state ->
        ref = Process.monitor(old_controller)

        %{
          state
          | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id),
            monitors: Map.put(state.monitors, ref, issue_id)
        }
      end)

      Process.exit(old_controller, :kill)

      wait_until(fn ->
        assert MapSet.member?(Dispatcher.state().running_issue_ids, issue_id)
      end)

      stop_registered_orchestrator(successor, issue_id)
    end

    @tag :capture_log
    test "old crash cleanup cannot erase a live successor worker fence" do
      ensure_dispatcher_running()
      issue_id = Ecto.UUID.generate()

      old_worker =
        Cympho.AdapterSessions.spawn_registered(
          make_ref(),
          [runtime_issue_id: issue_id],
          fn -> Process.sleep(:infinity) end
        )

      successor =
        Cympho.AdapterSessions.spawn_registered(
          make_ref(),
          [runtime_issue_id: issue_id],
          fn -> Process.sleep(:infinity) end
        )

      :sys.replace_state(Process.whereis(Dispatcher), fn %State{} = state ->
        ref = Process.monitor(old_worker)

        %{
          state
          | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id),
            monitors:
              Map.put(state.monitors, ref, {:adapter_cleanup, issue_id, :old_crash, :crash})
        }
      end)

      Process.exit(old_worker, :kill)

      wait_until(fn ->
        assert MapSet.member?(Dispatcher.state().running_issue_ids, issue_id)
      end)

      Process.exit(successor, :kill)
    end

    @tag :capture_log
    test "a crashed (non-graceful) orchestrator frees its slot" do
      ensure_dispatcher_running()

      issue_id = "down-test-issue-#{System.unique_integer([:positive])}"

      # Simulate the dispatch bookkeeping: a monitored fake orchestrator.
      fake_orchestrator = spawn(fn -> Process.sleep(:infinity) end)

      :sys.replace_state(Process.whereis(Dispatcher), fn %State{} = state ->
        ref = Process.monitor(fake_orchestrator)

        %{
          state
          | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id),
            monitors: Map.put(state.monitors, ref, issue_id)
        }
      end)

      Process.exit(fake_orchestrator, :kill)

      # The DOWN must free the slot even though no :session_ended arrived
      # (brutal kills skip terminate/2).
      wait_until(fn ->
        state = Dispatcher.state()

        refute MapSet.member?(state.running_issue_ids, issue_id)
        refute Enum.any?(state.monitors, fn {_ref, id} -> id == issue_id end)
      end)
    end

    @tag :capture_log
    test "a gracefully stopped orchestrator frees its slot via session_ended" do
      ensure_dispatcher_running()

      issue_id = "graceful-test-issue-#{System.unique_integer([:positive])}"
      fake_orchestrator = spawn(fn -> Process.sleep(:infinity) end)

      :sys.replace_state(Process.whereis(Dispatcher), fn %State{} = state ->
        ref = Process.monitor(fake_orchestrator)

        %{
          state
          | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id),
            monitors: Map.put(state.monitors, ref, issue_id)
        }
      end)

      # Graceful path: terminate/2 sends :session_ended, then the process
      # exits :normal.
      send(Process.whereis(Dispatcher), {:session_ended, issue_id, :normal})
      Process.exit(fake_orchestrator, :kill)

      wait_until(fn ->
        state = Dispatcher.state()

        refute MapSet.member?(state.running_issue_ids, issue_id)
        refute Enum.any?(state.monitors, fn {_ref, id} -> id == issue_id end)
      end)
    end

    @tag :capture_log
    test "a crashed orchestrator retains its issue slot until its registered child worker exits" do
      ensure_dispatcher_running()
      issue_id = Ecto.UUID.generate()
      session_id = make_ref()
      parent = self()
      root = Path.join(System.tmp_dir!(), "cympho-dispatcher-cleanup-#{System.unique_integer()}")
      gate = Path.join(root, "gate")
      command = Path.join(root, "child")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)
      {"", 0} = System.cmd("mkfifo", [gate], stderr_to_stdout: true)

      File.write!(command, """
      #!/bin/sh
      IFS= read -r _ < '#{gate}'
      """)

      File.chmod!(command, 0o755)

      fake_orchestrator =
        spawn(fn ->
          controller = self()

          Cympho.AdapterSessions.spawn_registered(session_id, fn ->
            controller_monitor = Process.monitor(controller)

            port =
              Port.open({:spawn_executable, String.to_charlist(command)}, [
                :binary,
                :exit_status,
                :use_stdio
              ])

            {:os_pid, os_pid} = Port.info(port, :os_pid)
            send(parent, {:cleanup_worker_started, self(), os_pid})

            assert_receive {:DOWN, ^controller_monitor, :process, ^controller, :killed}, 1_000
            send(parent, :cleanup_waiting_for_child)
            assert_receive {^port, {:exit_status, 0}}, 2_000
            Cympho.AdapterSessions.unregister(session_id)
          end)

          Process.sleep(:infinity)
        end)

      assert_receive {:cleanup_worker_started, worker, os_pid}, 1_000

      :sys.replace_state(Process.whereis(Dispatcher), fn %State{} = state ->
        ref = Process.monitor(fake_orchestrator)

        %{
          state
          | running_issue_ids: MapSet.put(state.running_issue_ids, issue_id),
            monitors: Map.put(state.monitors, ref, issue_id)
        }
      end)

      Process.exit(fake_orchestrator, :kill)
      assert_receive :cleanup_waiting_for_child, 1_000

      state = Dispatcher.state()
      assert MapSet.member?(state.running_issue_ids, issue_id)
      assert Process.alive?(worker)

      assert match?(
               {_output, 0},
               System.cmd("/bin/kill", ["-0", to_string(os_pid)], stderr_to_stdout: true)
             )

      File.write!(gate, "exit\n")

      wait_until(fn ->
        state = Dispatcher.state()
        refute MapSet.member?(state.running_issue_ids, issue_id)
      end)

      refute Process.alive?(worker)

      refute match?(
               {_output, 0},
               System.cmd("/bin/kill", ["-0", to_string(os_pid)], stderr_to_stdout: true)
             )
    end
  end

  describe "max_concurrent/0" do
    setup do
      original = Application.get_env(:cympho, :orchestrator, [])
      on_exit(fn -> Application.put_env(:cympho, :orchestrator, original) end)
      %{original: original}
    end

    test "honours a runtime setting", %{original: original} do
      Application.put_env(
        :cympho,
        :orchestrator,
        Keyword.put(original, :max_concurrent_agents, 12)
      )

      assert Dispatcher.max_concurrent() == 12
    end

    test "falls back to the machine's schedulers instead of a compiled-in 3", %{
      original: original
    } do
      # The ceiling used to be `Application.compile_env(..., 3)`: every install
      # ran three concurrent agents across all tenants, and raising it required
      # rebuilding the release.
      Application.put_env(
        :cympho,
        :orchestrator,
        Keyword.delete(original, :max_concurrent_agents)
      )

      derived = Dispatcher.max_concurrent()

      assert derived >= 4
      assert derived <= 32
      assert derived >= :erlang.system_info(:schedulers_online)
    end

    test "ignores a nonsensical setting", %{original: original} do
      for bad <- [0, -1, "many", nil] do
        Application.put_env(
          :cympho,
          :orchestrator,
          Keyword.put(original, :max_concurrent_agents, bad)
        )

        assert Dispatcher.max_concurrent() >= 4
      end
    end
  end

  describe "runnable_candidate?/1" do
    @company_id Ecto.UUID.generate()

    test "parks blocked issues even when they have no blocker relations" do
      refute Dispatcher.runnable_candidate?(%Issue{
               status: :blocked,
               company_id: @company_id,
               blocked_by: []
             })
    end

    test "rejects issues with active blockers and accepts resolved blockers" do
      refute Dispatcher.runnable_candidate?(%Issue{
               status: :todo,
               company_id: @company_id,
               blocked_by: [%Issue{status: :in_progress}]
             })

      assert Dispatcher.runnable_candidate?(%Issue{
               status: :todo,
               company_id: @company_id,
               blocked_by: [%Issue{status: :cancelled}]
             })
    end

    test "rejects issue-level paused work without changing workflow status" do
      refute Dispatcher.runnable_candidate?(%Issue{
               status: :todo,
               company_id: @company_id,
               blocked_by: [],
               monitor_state: %{"issue_runtime" => %{"paused" => true}}
             })
    end

    test "rejects issues with nil company_id (fail-closed tenancy)" do
      refute Dispatcher.runnable_candidate?(%Issue{
               status: :todo,
               company_id: nil,
               blocked_by: [],
               monitor_state: %{}
             })
    end
  end

  # Helpers

  defp ensure_dispatcher_running do
    unless Process.whereis(Dispatcher) do
      {:ok, _} = Dispatcher.start_link([])
    end
  end

  defp start_registered_orchestrator(issue_id) do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, issue_id, nil)
        send(parent, {:orchestrator_registered, self(), issue_id})
        receive do: (:stop -> :ok)
      end)

    assert_receive {:orchestrator_registered, ^pid, ^issue_id}, 2_000
    pid
  end

  defp stop_registered_orchestrator(pid, issue_id) do
    monitor = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
    send(Dispatcher, {:session_ended, issue_id, :normal})
    _ = Dispatcher.state()
    :ok
  end
end

defmodule Cympho.Orchestrator.DispatcherDbTest do
  use Cympho.DataCase, async: false

  import Mock
  import Cympho.WaitHelpers
  import Cympho.GoalRunsFixtures

  alias Cympho.{Agents, Companies, Issues, Orchestrator, Runtime}
  alias Cympho.GoalRuns
  alias Cympho.Orchestrator.Dispatcher
  alias Cympho.Orchestrator.Dispatcher.State

  @moduletag :capture_log

  setup do
    unless Process.whereis(Cympho.OrchestratorRegistry) do
      start_supervised!({Registry, keys: :unique, name: Cympho.OrchestratorRegistry})
    end

    original = Application.get_env(:cympho, :orchestrator, [])
    Application.put_env(:cympho, :orchestrator, Keyword.put(original, :enabled, true))
    on_exit(fn -> Application.put_env(:cympho, :orchestrator, original) end)

    {:ok, company} =
      Companies.create_company(%{
        name: "Dispatcher DB Co #{System.unique_integer([:positive])}",
        slug: "disp-db-#{System.unique_integer([:positive])}"
      })

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Dispatch Agent",
        role: "engineer",
        status: :idle,
        company_id: company.id,
        adapter: :claude_code
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Dispatchable issue",
        description: "Test",
        status: :todo,
        company_id: company.id,
        assignee_id: agent.id,
        assigned_role: "engineer"
      })

    %{company: company, agent: agent, issue: issue}
  end

  describe "restart live-session accounting" do
    test "rebuilds and monitors a surviving registered orchestrator", %{
      company: company
    } do
      {:ok, survivor_agent} =
        Agents.create_agent(%{
          name: "Restart survivor",
          role: :engineer,
          status: :idle,
          company_id: company.id,
          adapter: :claude_code
        })

      {:ok, survivor_issue} =
        Issues.create_issue(%{
          title: "Surviving in-progress session",
          status: :todo,
          company_id: company.id,
          assignee_id: survivor_agent.id
        })

      {:ok, checked_out} = Issues.checkout_issue(survivor_issue, survivor_agent)
      survivor = start_registered_orchestrator(checked_out.id)

      state = Dispatcher.rebuild_live_sessions(State.new())

      assert state.running_issue_ids == MapSet.new([checked_out.id])
      assert [{monitor_ref, checked_out_id}] = Map.to_list(state.monitors)
      assert checked_out_id == checked_out.id

      Process.exit(survivor, :kill)
      assert_receive {:DOWN, ^monitor_ref, :process, ^survivor, :killed}, 2_000
    end

    test "ignores dead registry entries and live entries without an in-progress issue", %{
      agent: agent,
      company: company,
      issue: todo_issue
    } do
      stale_live = start_registered_orchestrator(todo_issue.id)

      {:ok, stale_bound_issue} =
        Issues.create_issue(%{
          title: "Stale terminal checkout owner",
          status: :todo,
          company_id: company.id,
          assignee_id: agent.id
        })

      {:ok, terminal_run} =
        Cympho.HeartbeatEngine.create_run(%{
          company_id: company.id,
          agent_id: agent.id,
          issue_id: stale_bound_issue.id,
          adapter: "claude_code"
        })

      {:ok, terminal_run} = Cympho.HeartbeatEngine.cancel_run(terminal_run)

      stale_bound_issue =
        stale_bound_issue
        |> Ecto.Changeset.change(%{
          status: :in_progress,
          checked_out_at: DateTime.utc_now() |> DateTime.truncate(:second),
          checkout_run_id: terminal_run.id
        })
        |> Cympho.Repo.update!()

      stale_bound = start_registered_orchestrator(stale_bound_issue.id)

      dead_issue_id = Ecto.UUID.generate()
      dead = start_registered_orchestrator(dead_issue_id)
      dead_ref = Process.monitor(dead)
      Process.exit(dead, :kill)
      assert_receive {:DOWN, ^dead_ref, :process, ^dead, :killed}, 2_000

      state = Dispatcher.rebuild_live_sessions(State.new())

      assert state.running_issue_ids == MapSet.new()
      assert state.monitors == %{}
      Process.exit(stale_live, :kill)
      Process.exit(stale_bound, :kill)
    end

    test "a surviving session consumes the rebuilt global slot", %{
      company: company,
      issue: candidate
    } do
      {survivor, survivor_issue} = create_registered_survivor(company)
      original = Application.get_env(:cympho, :orchestrator, [])

      Application.put_env(
        :cympho,
        :orchestrator,
        Keyword.put(original, :max_concurrent_agents, 1)
      )

      on_exit(fn -> Application.put_env(:cympho, :orchestrator, original) end)
      state = Dispatcher.rebuild_live_sessions(State.new())
      test_pid = self()

      with_mocks([
        {Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
        {Orchestrator, [],
         [
           start_and_run: fn issue, _agent_id ->
             send(test_pid, {:unexpected_dispatch, issue.id})
             {:ok, spawn(fn -> Process.sleep(:infinity) end)}
           end,
           whereis: fn
             id when id == survivor_issue.id -> survivor
             _id -> nil
           end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]) do
        assert {:noreply, %State{} = after_poll} =
                 Dispatcher.handle_info({:poll_company, company.id}, state)

        assert MapSet.member?(after_poll.running_issue_ids, survivor_issue.id)
        refute_received {:unexpected_dispatch, _issue_id}
        assert Issues.get_issue!(candidate.id).status == :todo
      end
    end

    test "a surviving session consumes its rebuilt company slot", %{
      company: company,
      issue: candidate
    } do
      {survivor, survivor_issue} = create_registered_survivor(company)
      original = Application.get_env(:cympho, :orchestrator, [])

      Application.put_env(
        :cympho,
        :orchestrator,
        Keyword.put(original, :max_concurrent_agents, 2)
      )

      on_exit(fn -> Application.put_env(:cympho, :orchestrator, original) end)

      {:ok, _company} =
        Companies.execute_company_update(company, %{
          governance_config: %{"limits" => %{"max_concurrent_runs" => 1}}
        })

      state = Dispatcher.rebuild_live_sessions(State.new())
      test_pid = self()

      with_mocks([
        {Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
        {Orchestrator, [],
         [
           start_and_run: fn issue, _agent_id ->
             send(test_pid, {:unexpected_dispatch, issue.id})
             {:ok, spawn(fn -> Process.sleep(:infinity) end)}
           end,
           whereis: fn
             id when id == survivor_issue.id -> survivor
             _id -> nil
           end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]) do
        assert {:noreply, %State{} = after_poll} =
                 Dispatcher.handle_info({:poll_company, company.id}, state)

        assert MapSet.member?(after_poll.running_issue_ids, survivor_issue.id)
        refute_received {:unexpected_dispatch, _issue_id}
        assert Issues.get_issue!(candidate.id).status == :todo
      end
    end
  end

  test "explicit issue stop defers release when only an orphan worker remains", %{
    agent: agent,
    issue: issue
  } do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {:ok, issue} =
      Issues.update_issue(issue, %{
        status: :in_progress,
        checked_out_at: now,
        started_at: now
      })

    parent = self()
    session_id = make_ref()

    controller =
      spawn(fn ->
        worker =
          Cympho.AdapterSessions.spawn_registered(
            session_id,
            [runtime_issue_id: issue.id],
            fn ->
              receive do
                {:cancel_session, ^session_id, _reason} ->
                  send(parent, {:orphan_cancelled, self()})
                  receive do: (:finish_cleanup -> :ok)
              end
            end
          )

        send(parent, {:orphan_worker, worker})
        Process.sleep(:infinity)
      end)

    assert_receive {:orphan_worker, worker}, 1_000
    Process.exit(controller, :kill)
    assert_receive {:orphan_cancelled, ^worker}, 1_000

    assert {:ok, result} = Dispatcher.stop_issue(issue.id, :operator_issue_pause)
    assert issue.id in result.deferred_issue_ids
    assert Issues.get_issue!(issue.id).status == :in_progress
    assert agent.id == issue.assignee_id

    send(worker, :finish_cleanup)
    wait_until(fn -> refute Process.alive?(worker) end)

    wait_until(fn ->
      assert {:ok, []} = Cympho.AdapterSessions.owners_for_issue(issue.id)
    end)

    # Drain this test's deferred cleanup before its sandbox owner exits. The
    # application Dispatcher may not share this test's DB connection, so it
    # deliberately retries rather than completing database cleanup here.
    send(Dispatcher, {:session_ended, issue.id, :normal})
    refute MapSet.member?(Dispatcher.state().running_issue_ids, issue.id)
  end

  test "admits blocked issue with pending issue_children_completed wake", %{
    company: company,
    agent: agent
  } do
    {:ok, issue} =
      Issues.create_issue(%{
        title: "Soft parked parent",
        status: :blocked,
        company_id: company.id,
        assignee_id: agent.id,
        assigned_role: "engineer"
      })

    {:ok, _wake} =
      Cympho.Wakes.do_wake_agent(
        agent.id,
        issue.id,
        "issue_children_completed",
        "system",
        nil,
        %{}
      )

    preloaded = Issues.get_issue!(issue.id) |> Cympho.Repo.preload([:blocked_by, :company])
    assert Dispatcher.runnable_candidate?(preloaded)
  end

  test "admits blocked issue with pending escalation_from_subordinate wake", %{
    company: company,
    agent: agent
  } do
    {:ok, issue} =
      Issues.create_issue(%{
        title: "Escalated blocked",
        status: :blocked,
        company_id: company.id,
        assignee_id: agent.id,
        assigned_role: "engineer"
      })

    {:ok, _wake} =
      Cympho.Wakes.do_wake_agent(
        agent.id,
        issue.id,
        "escalation_from_subordinate",
        "system",
        nil,
        %{}
      )

    preloaded = Issues.get_issue!(issue.id) |> Cympho.Repo.preload([:blocked_by, :company])
    assert Dispatcher.runnable_candidate?(preloaded)
  end

  test "one tenant's backlog does not starve another tenant", %{
    company: company,
    agent: agent,
    issue: issue
  } do
    # Candidates used to come from one globally priority-ordered window. A
    # tenant holding the top rows of that window starved everyone else
    # outright: nobody else's issues were even loaded, so rejecting the busy
    # tenant's candidates admitted no one and the slots simply went unused.
    for n <- 1..30 do
      {:ok, _hog} =
        Issues.create_issue(%{
          title: "Loud tenant critical #{n}",
          description: "Outranks everything the quiet tenant has",
          status: :todo,
          priority: :critical,
          company_id: company.id,
          assignee_id: agent.id,
          assigned_role: "engineer"
        })
    end

    unique = System.unique_integer([:positive])

    {:ok, quiet_company} =
      Companies.create_company(%{
        name: "Quiet Co #{unique}",
        slug: "quiet-co-#{unique}",
        issue_prefix: "QC"
      })

    {:ok, quiet_agent} =
      Agents.create_agent(%{
        name: "Quiet Agent",
        role: "engineer",
        status: :idle,
        company_id: quiet_company.id,
        adapter: :claude_code
      })

    {:ok, quiet_issue} =
      Issues.create_issue(%{
        title: "Quiet tenant low priority",
        description: "Ranks below every issue the loud tenant has",
        status: :todo,
        priority: :low,
        company_id: quiet_company.id,
        assignee_id: quiet_agent.id,
        assigned_role: "engineer"
      })

    test_pid = self()

    with_mocks([
      {Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
      {Orchestrator, [],
       [
         start_and_run: fn checked_out, _agent_id ->
           send(test_pid, {:dispatched, checked_out.company_id})
           {:ok, spawn(fn -> Process.sleep(200) end)}
         end,
         whereis: fn _issue_id -> nil end,
         stop: fn _issue_id, _reason -> :ok end
       ]}
    ]) do
      assert {:noreply, %State{}} = Dispatcher.handle_info(:poll, State.new())

      dispatched = collect_dispatched([])

      assert quiet_company.id in dispatched,
             "the quiet tenant never got a slot: #{inspect(dispatched)}"

      # The loud tenant is not shut out either — fair share, not round-robin
      # starvation in the other direction.
      assert company.id in dispatched

      assert Issues.get_issue!(quiet_issue.id).status == :in_progress
      assert Issues.get_issue!(issue.id).company_id == company.id
    end
  end

  test "paused issues at the head of the queue do not starve dispatch", %{
    company: company,
    agent: agent,
    issue: issue
  } do
    # Runnability is filtered in Elixir after the SQL LIMIT, so a full page of
    # non-runnable issues used to leave nothing to dispatch — for every tenant,
    # on every poll, indefinitely. Nothing clears a runtime pause on a timer,
    # and a budget hard stop sets that flag automatically.
    for n <- 1..14 do
      {:ok, paused} =
        Issues.create_issue(%{
          title: "Paused critical #{n}",
          description: "Ranks above the dispatchable issue",
          status: :todo,
          priority: :critical,
          company_id: company.id,
          assignee_id: agent.id,
          assigned_role: "engineer"
        })

      {:ok, _} = Issues.pause_issue_runtime(paused, reason: "budget hard stop")
    end

    test_pid = self()

    with_mocks([
      {Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
      {Orchestrator, [],
       [
         start_and_run: fn checked_out, _agent_id ->
           send(test_pid, {:dispatched, checked_out.id})
           {:ok, spawn(fn -> Process.sleep(200) end)}
         end,
         whereis: fn _issue_id -> nil end,
         stop: fn _issue_id, _reason -> :ok end
       ]}
    ]) do
      assert {:noreply, %State{} = state} =
               Dispatcher.handle_info({:poll_company, company.id}, State.new())

      assert_received {:dispatched, dispatched_id}
      assert dispatched_id == issue.id
      assert MapSet.member?(state.running_issue_ids, issue.id)
    end
  end

  test "orchestrator start failure releases the checkout so the retry can run", %{
    company: company,
    issue: issue
  } do
    with_mocks([
      {Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
      {Orchestrator, [],
       [
         start_and_run: fn _issue, _agent_id -> {:error, :boom} end,
         whereis: fn _issue_id -> nil end,
         stop: fn _issue_id, _reason -> :ok end
       ]}
    ]) do
      # Drive one poll inline (the dispatcher GenServer is disabled in tests).
      assert {:noreply, %State{} = state} =
               Dispatcher.handle_info({:poll_company, company.id}, State.new())

      # The failed start must not leave the issue checked out in
      # :in_progress — that state is invisible to the candidate query, so
      # the scheduled retry would never fire.
      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.status == :todo
      assert reloaded.assignee_id == nil

      assert %{attempts: 1} = state.retry_attempts[issue.id]
      refute MapSet.member?(state.running_issue_ids, issue.id)
    end
  end

  test "advisory local denial consumes no slot while a later gateway dispatches", %{
    company: company,
    agent: local_agent,
    issue: local_issue
  } do
    {:ok, local_agent} =
      Agents.update_agent(local_agent, %{
        adapter: :process,
        config: %{"command" => "echo", "repo_capable" => true}
      })

    {:ok, local_issue} = Issues.update_issue(local_issue, %{priority: :critical})

    {:ok, gateway_agent} =
      Agents.create_agent(%{
        name: "Later gateway CEO",
        role: :ceo,
        status: :idle,
        company_id: company.id,
        adapter: :http,
        config: %{"url" => "https://example.com/runtime"}
      })

    {:ok, gateway_issue} =
      Issues.create_issue(%{
        title: "Strategic gateway follow-up",
        description: "CEO task after a deferred local candidate",
        status: :todo,
        priority: :high,
        company_id: company.id,
        assignee_id: gateway_agent.id,
        assigned_role: "ceo"
      })

    test_pid = self()
    local_issue_id = local_issue.id

    with_mocks([
      {Cympho.RuntimeAdmission, [],
       [
         available: fn
           Cympho.Adapters.ProcessAdapter -> {:error, :local_slots_exhausted}
           Cympho.Adapters.HttpAdapter -> :ok
         end
       ]},
      {Orchestrator, [],
       [
         start_and_run: fn checked_out, _agent_id ->
           send(test_pid, {:provider_started, checked_out.id})
           {:ok, spawn(fn -> Process.sleep(200) end)}
         end,
         whereis: fn _issue_id -> nil end,
         stop: fn _issue_id, _reason -> :ok end
       ]}
    ]) do
      assert {:noreply, %State{} = state} =
               Dispatcher.handle_info({:poll_company, company.id}, State.new())

      assert_received {:provider_started, gateway_id}
      assert gateway_id == gateway_issue.id
      refute_received {:provider_started, ^local_issue_id}

      local = Issues.get_issue!(local_issue.id)
      gateway = Issues.get_issue!(gateway_issue.id)

      assert local.status == :todo
      assert local.assignee_id == local_agent.id
      assert gateway.status == :in_progress

      refute Map.has_key?(state.retry_attempts, local.id)
      refute MapSet.member?(state.running_issue_ids, local.id)
      assert MapSet.member?(state.running_issue_ids, gateway.id)
      assert MapSet.size(state.running_issue_ids) == 1
    end
  end

  test "orchestrator ownership conflict preserves a successor run checkout", %{
    company: company,
    agent: agent,
    issue: issue
  } do
    test_pid = self()

    with_mocks([
      {Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
      {Orchestrator, [],
       [
         start_and_run: fn checked_out, agent_id ->
           assert {:ok, successor_run} =
                    Cympho.HeartbeatEngine.create_run(%{
                      company_id: checked_out.company_id,
                      agent_id: agent_id,
                      issue_id: checked_out.id,
                      adapter: "claude_code",
                      bind_checkout: true
                    })

           send(test_pid, {:successor_run, successor_run.id})
           {:error, {:checkout_run_bind_failed, :checkout_run_conflict}}
         end,
         whereis: fn _issue_id -> nil end,
         stop: fn _issue_id, _reason -> :ok end
       ]}
    ]) do
      assert {:noreply, %State{} = state} =
               Dispatcher.handle_info({:poll_company, company.id}, State.new())

      assert_received {:successor_run, successor_run_id}

      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.status == :in_progress
      assert reloaded.assignee_id == agent.id
      assert reloaded.checkout_run_id == successor_run_id
      assert reloaded.checked_out_at

      assert {:ok, %{status: "pending"}} =
               Cympho.HeartbeatEngine.get_run(successor_run_id)

      assert %{attempts: 1} = state.retry_attempts[issue.id]
      refute MapSet.member?(state.running_issue_ids, issue.id)
    end
  end

  describe "crash reclaim (orchestrator DOWN)" do
    test "recovers an old run before releasing its unbound checkout", %{
      agent: agent,
      company: company,
      issue: issue
    } do
      dispatcher = ensure_dispatcher_for_db_tests()
      # Shared sandbox covers most cases; allow is belt-and-suspenders when
      # the dispatcher GenServer predates this test's owner.
      Ecto.Adapters.SQL.Sandbox.allow(Cympho.Repo, self(), dispatcher)

      {:ok, checked_out} = Issues.checkout_issue(issue, agent)
      assert checked_out.status == :in_progress
      assert checked_out.assignee_id == agent.id
      assert is_nil(Orchestrator.whereis(checked_out.id))

      checked_out = backdate_checkout(checked_out)

      assert {:ok, run} =
               Cympho.HeartbeatEngine.create_run(%{
                 company_id: company.id,
                 agent_id: agent.id,
                 issue_id: checked_out.id,
                 adapter: "claude_code"
               })

      run = backdate_run(run)

      # Simulate a monitored fake orchestrator that dies non-gracefully so
      # release_crashed_session_issue runs (brutal kill skips terminate/2).
      fake_orchestrator = spawn(fn -> Process.sleep(:infinity) end)

      :sys.replace_state(dispatcher, fn %State{} = state ->
        ref = Process.monitor(fake_orchestrator)

        %{
          state
          | running_issue_ids: MapSet.put(state.running_issue_ids, checked_out.id),
            monitors: Map.put(state.monitors, ref, checked_out.id)
        }
      end)

      Process.exit(fake_orchestrator, :kill)

      wait_until(fn ->
        reloaded = Issues.get_issue!(issue.id)
        assert reloaded.status == :todo
        assert is_nil(reloaded.checkout_run_id)
        assert is_nil(reloaded.checked_out_at)
        assert reloaded.assignee_id == agent.id
      end)

      assert {:ok, %{status: "cancelled"}} = Cympho.HeartbeatEngine.get_run(run.id)

      for source_type <- ["heartbeat_run", "issue_checkout"] do
        assert Cympho.Repo.aggregate(
                 Ecto.Query.from(c in Cympho.Recovery.RecoveryCase,
                   where: c.issue_id == ^issue.id and c.source_type == ^source_type
                 ),
                 :count
               ) == 1
      end

      assert Cympho.Repo.aggregate(
               Ecto.Query.from(a in Cympho.Recovery.RecoveryAttempt,
                 join: c in Cympho.Recovery.RecoveryCase,
                 on: c.id == a.recovery_case_id,
                 where: c.issue_id == ^issue.id
               ),
               :count
             ) == 2

      # The Dispatcher may still be inside the DOWN handler: let it finish
      # before this test's sandbox goes.
      _ = GenServer.call(dispatcher, :state)
    end

    test "a fresh crash run is deferred and remains recoverable after becoming stale", %{
      agent: agent,
      company: company,
      issue: issue
    } do
      dispatcher = ensure_dispatcher_for_db_tests()
      Ecto.Adapters.SQL.Sandbox.allow(Cympho.Repo, self(), dispatcher)

      {:ok, checked_out} = Issues.checkout_issue(issue, agent)

      assert {:ok, run} =
               Cympho.HeartbeatEngine.create_run(%{
                 company_id: company.id,
                 agent_id: agent.id,
                 issue_id: checked_out.id,
                 adapter: "claude_code"
               })

      fake_orchestrator = spawn(fn -> Process.sleep(:infinity) end)

      :sys.replace_state(dispatcher, fn %State{} = state ->
        ref = Process.monitor(fake_orchestrator)

        %{
          state
          | running_issue_ids: MapSet.put(state.running_issue_ids, checked_out.id),
            monitors: Map.put(state.monitors, ref, checked_out.id)
        }
      end)

      Process.exit(fake_orchestrator, :kill)

      wait_until(fn ->
        refute MapSet.member?(Dispatcher.state().running_issue_ids, checked_out.id)
      end)

      assert Issues.get_issue!(issue.id).status == :in_progress
      assert {:ok, %{status: "pending"}} = Cympho.HeartbeatEngine.get_run(run.id)

      refute Cympho.Repo.exists?(
               Ecto.Query.from(c in Cympho.Recovery.RecoveryCase,
                 where: c.issue_id == ^issue.id
               )
             )

      stale = backdate_run(run)

      assert {:ok, %{outcome: :recovered}} = Cympho.Recovery.recover_orphaned_run(stale)
      assert {:ok, %{status: "cancelled"}} = Cympho.HeartbeatEngine.get_run(run.id)

      recovered_issue = Issues.get_issue!(issue.id)
      assert recovered_issue.status == :todo
      assert is_nil(recovered_issue.checkout_run_id)
      assert is_nil(recovered_issue.checked_out_at)

      assert Cympho.Repo.aggregate(
               Ecto.Query.from(c in Cympho.Recovery.RecoveryCase,
                 where: c.issue_id == ^issue.id
               ),
               :count
             ) == 2
    end

    test "recovers the durably stale pre-crash run that owns the checkout", %{
      agent: agent,
      company: company,
      issue: issue
    } do
      dispatcher = ensure_dispatcher_for_db_tests()
      Ecto.Adapters.SQL.Sandbox.allow(Cympho.Repo, self(), dispatcher)

      {:ok, checked_out} = Issues.checkout_issue(issue, agent)

      assert {:ok, run} =
               Cympho.HeartbeatEngine.create_run(%{
                 company_id: company.id,
                 agent_id: agent.id,
                 issue_id: checked_out.id,
                 adapter: "claude_code",
                 bind_checkout: true
               })

      run = backdate_run(run)
      assert Issues.get_issue!(issue.id).checkout_run_id == run.id

      fake_orchestrator = spawn(fn -> Process.sleep(:infinity) end)

      :sys.replace_state(dispatcher, fn %State{} = state ->
        ref = Process.monitor(fake_orchestrator)

        %{
          state
          | running_issue_ids: MapSet.put(state.running_issue_ids, issue.id),
            monitors: Map.put(state.monitors, ref, issue.id)
        }
      end)

      Process.exit(fake_orchestrator, :kill)

      wait_until(fn ->
        assert {:ok, %{status: "cancelled"}} = Cympho.HeartbeatEngine.get_run(run.id)
        recovered_issue = Issues.get_issue!(issue.id)
        assert recovered_issue.status == :todo
        assert is_nil(recovered_issue.checkout_run_id)
        assert is_nil(recovered_issue.checked_out_at)

        assert Cympho.Repo.exists?(
                 Ecto.Query.from(c in Cympho.Recovery.RecoveryCase,
                   where:
                     c.source_type == "heartbeat_run" and c.source_id == ^run.id and
                       c.state == "recovered"
                 )
               )
      end)

      assert Cympho.Repo.aggregate(
               Ecto.Query.from(c in Cympho.Recovery.RecoveryCase,
                 where:
                   c.source_type == "heartbeat_run" and c.source_id == ^run.id and
                     c.state == "recovered"
               ),
               :count
             ) == 1

      # The Dispatcher may still be inside the DOWN handler: let it finish
      # before this test's sandbox goes.
      _ = GenServer.call(dispatcher, :state)
    end

    test "does not clear a successor-bound checkout_run_id", %{
      agent: agent,
      company: company,
      issue: issue
    } do
      ensure_dispatcher_for_db_tests()

      {:ok, checked_out} = Issues.checkout_issue(issue, agent)

      # Snapshot as the crashed path would see it (no run bound yet).
      stale_snapshot = Issues.get_issue!(checked_out.id)
      assert is_nil(stale_snapshot.checkout_run_id)

      # Successor binds a run (bumps lock_version + sets checkout_run_id).
      assert {:ok, successor_run} =
               Cympho.HeartbeatEngine.create_run(%{
                 company_id: company.id,
                 agent_id: agent.id,
                 issue_id: checked_out.id,
                 adapter: "claude_code",
                 bind_checkout: true
               })

      bound = Issues.get_issue!(issue.id)
      assert bound.checkout_run_id == successor_run.id
      assert bound.lock_version > stale_snapshot.lock_version

      # Stale clear_checkout_lock (same CAS used by crash reclaim) must lose.
      assert {:error, :checkout_conflict} =
               Issues.clear_checkout_lock(stale_snapshot, :todo)

      still = Issues.get_issue!(issue.id)
      assert still.checkout_run_id == successor_run.id
      assert still.assignee_id == agent.id
      assert still.status == :in_progress
    end

    test "does not cancel a successor-bound run on crash reclaim", %{
      agent: agent,
      company: company,
      issue: issue
    } do
      dispatcher = ensure_dispatcher_for_db_tests()
      Ecto.Adapters.SQL.Sandbox.allow(Cympho.Repo, self(), dispatcher)

      {:ok, checked_out} = Issues.checkout_issue(issue, agent)

      # Dead-session leftover run (not bound) must be safe to recover later;
      # the successor run must never be cancelled by crash reclaim.
      assert {:ok, _dead_run} =
               Cympho.HeartbeatEngine.create_run(%{
                 company_id: company.id,
                 agent_id: agent.id,
                 issue_id: checked_out.id,
                 adapter: "claude_code"
               })

      assert {:ok, successor_run} =
               Cympho.HeartbeatEngine.create_run(%{
                 company_id: company.id,
                 agent_id: agent.id,
                 issue_id: checked_out.id,
                 adapter: "claude_code",
                 bind_checkout: true
               })

      bound = Issues.get_issue!(issue.id)
      assert bound.checkout_run_id == successor_run.id
      assert bound.status == :in_progress

      fake_orchestrator = spawn(fn -> Process.sleep(:infinity) end)

      :sys.replace_state(dispatcher, fn %State{} = state ->
        ref = Process.monitor(fake_orchestrator)

        %{
          state
          | running_issue_ids: MapSet.put(state.running_issue_ids, checked_out.id),
            monitors: Map.put(state.monitors, ref, checked_out.id)
        }
      end)

      Process.exit(fake_orchestrator, :kill)

      wait_until(fn ->
        state = Dispatcher.state()
        refute MapSet.member?(state.running_issue_ids, checked_out.id)
      end)

      # Give the DOWN handler time to finish reclaim after slot free.
      wait_until(fn ->
        still = Issues.get_issue!(issue.id)
        assert still.status == :in_progress
        assert still.checkout_run_id == successor_run.id
        assert still.assignee_id == agent.id

        assert {:ok, %{status: "pending"}} =
                 Cympho.HeartbeatEngine.get_run(successor_run.id)
      end)
    end
  end

  describe "recover_orphaned_in_progress/0" do
    test "reclaims stranded :in_progress keeping assignee when no orchestrator", %{
      agent: agent,
      issue: issue
    } do
      {:ok, checked_out} = Issues.checkout_issue(issue, agent)
      assert checked_out.status == :in_progress

      checked_out = backdate_checkout(checked_out)
      assert checked_out.assignee_id == agent.id
      assert is_nil(Orchestrator.whereis(checked_out.id))

      result = Dispatcher.recover_orphaned_in_progress()

      assert result.recovered >= 1
      assert result.exhausted == 0

      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.status == :todo
      assert reloaded.assignee_id == agent.id
      assert is_nil(reloaded.checked_out_at)
      assert is_nil(reloaded.checkout_run_id)
    end

    test "does not release when a live orchestrator is registered", %{
      agent: agent,
      issue: issue
    } do
      {:ok, checked_out} = Issues.checkout_issue(issue, agent)
      assert checked_out.status == :in_progress

      checked_out = backdate_checkout(checked_out)

      {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, checked_out.id, nil)
      assert is_pid(Orchestrator.whereis(checked_out.id))

      result = Dispatcher.recover_orphaned_in_progress()

      assert result.skipped >= 1

      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.status == :in_progress
      assert reloaded.assignee_id == agent.id
    end

    test "does not reclaim a fresh checkout during the cross-node startup window", %{
      agent: agent,
      issue: issue
    } do
      {:ok, checked_out} = Issues.checkout_issue(issue, agent)
      assert is_nil(Orchestrator.whereis(checked_out.id))

      result = Dispatcher.recover_orphaned_in_progress()

      assert result.recovered == 0
      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.status == :in_progress
      assert reloaded.checked_out_at == checked_out.checked_out_at
    end

    test "re-checks live orchestrator inside reclaim before cancel_and_release", %{
      agent: agent,
      issue: issue
    } do
      {:ok, checked_out} = Issues.checkout_issue(issue, agent)
      assert checked_out.status == :in_progress
      assert is_nil(Orchestrator.whereis(checked_out.id))

      checked_out = backdate_checkout(checked_out)

      # Outer recover_orphaned_in_progress sees no orch (first whereis), then a
      # successor registers before reclaim_orphaned_issue mutates — second live
      # check must skip cancel_and_release / clear_checkout_lock.
      call_count = :atomics.new(1, signed: false)

      with_mocks([
        {Orchestrator, [],
         [
           whereis: fn issue_id ->
             if issue_id == checked_out.id do
               n = :atomics.add_get(call_count, 1, 1)

               if n == 1 do
                 nil
               else
                 # Live pid for subsequent checks inside reclaim_orphaned_issue.
                 self()
               end
             else
               nil
             end
           end
         ]}
      ]) do
        result = Dispatcher.recover_orphaned_in_progress()

        assert result.skipped >= 1

        reloaded = Issues.get_issue!(issue.id)
        assert reloaded.status == :in_progress
        assert reloaded.assignee_id == agent.id
        assert reloaded.checked_out_at
      end
    end

    test "does not release when a non-terminal run exists", %{
      agent: agent,
      company: company,
      issue: issue
    } do
      {:ok, checked_out} = Issues.checkout_issue(issue, agent)

      checked_out = backdate_checkout(checked_out)

      {:ok, _run} =
        Cympho.HeartbeatEngine.create_run(%{
          company_id: company.id,
          agent_id: agent.id,
          issue_id: checked_out.id,
          adapter: "claude_code"
        })

      assert is_nil(Orchestrator.whereis(checked_out.id))

      result = Dispatcher.recover_orphaned_in_progress()

      assert result.skipped >= 1

      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.status == :in_progress
      assert reloaded.assignee_id == agent.id
    end
  end

  describe "poll recovers orphaned runs (zombie runs)" do
    test "do_poll terminalizes orphaned runs so they cannot pin reclaim", %{
      agent: agent,
      company: company,
      issue: issue
    } do
      {:ok, checked_out} = Issues.checkout_issue(issue, agent)

      assert {:ok, zombie_run} =
               Cympho.HeartbeatEngine.create_run(%{
                 company_id: company.id,
                 agent_id: agent.id,
                 issue_id: checked_out.id,
                 adapter: "claude_code"
               })

      assert zombie_run.status == "pending"
      assert is_nil(Orchestrator.whereis(checked_out.id))

      backdate_run(zombie_run)

      # Inline poll (same path as handle_info :poll / :poll_company) must run
      # recover_orphaned_runs — previously only handle_continue(:recover_orphans)
      # did, leaving zombies until restart.
      with_mocks([
        {Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
        {Orchestrator, [],
         [
           start_and_run: fn _issue, _agent_id -> {:error, :boom} end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]) do
        assert {:noreply, %State{}} =
                 Dispatcher.handle_info({:poll_company, company.id}, State.new())
      end

      assert {:ok, recovered} = Cympho.HeartbeatEngine.get_run(zombie_run.id)
      assert recovered.status == "cancelled"

      reloaded = Issues.get_issue!(issue.id)
      # Orphan issue reclaim can proceed once the zombie run is terminal.
      assert reloaded.status in [:todo, :in_progress]
    end

    test "handle_continue(:recover_orphans) still recovers orphaned runs", %{
      agent: agent,
      company: company,
      issue: issue
    } do
      {:ok, checked_out} = Issues.checkout_issue(issue, agent)

      assert {:ok, zombie_run} =
               Cympho.HeartbeatEngine.create_run(%{
                 company_id: company.id,
                 agent_id: agent.id,
                 issue_id: checked_out.id,
                 adapter: "claude_code"
               })

      backdate_run(zombie_run)

      assert {:noreply, %State{}} =
               Dispatcher.handle_continue(:recover_orphans, State.new())

      assert {:ok, recovered} = Cympho.HeartbeatEngine.get_run(zombie_run.id)
      assert recovered.status == "cancelled"
    end
  end

  describe "recover_stale_checkouts/0" do
    test "clears age-threshold checkouts while preserving assignee", %{
      agent: agent,
      issue: issue
    } do
      {:ok, checked_out} = Issues.checkout_issue(issue, agent)

      old =
        DateTime.utc_now()
        |> DateTime.add(-3 * 60 * 60, :second)
        |> DateTime.truncate(:second)

      checked_out
      |> Ecto.Changeset.change(%{checked_out_at: old})
      |> Cympho.Repo.update!()

      result = Dispatcher.recover_stale_checkouts()

      assert result.released >= 1
      assert result.exhausted == 0

      assert Cympho.Repo.exists?(
               Ecto.Query.from(c in Cympho.Recovery.RecoveryCase,
                 where:
                   c.issue_id == ^issue.id and c.source_type == "issue_checkout" and
                     c.state == "recovered"
               )
             )

      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.status == :todo
      assert reloaded.assignee_id == agent.id
      assert is_nil(reloaded.checked_out_at)
    end
  end

  defp backdate_checkout(issue) do
    old = DateTime.utc_now() |> DateTime.add(-16 * 60, :second) |> DateTime.truncate(:second)
    issue |> Ecto.Changeset.change(checked_out_at: old) |> Cympho.Repo.update!()
  end

  defp backdate_run(run) do
    old = DateTime.utc_now() |> DateTime.add(-16 * 60, :second) |> DateTime.truncate(:second)
    run |> Ecto.Changeset.change(inserted_at: old) |> Cympho.Repo.update!()
  end

  describe "poll scheduling" do
    test "a stale sender cannot poison the replacement dispatcher's demand gate" do
      old_pid = Process.whereis(Dispatcher)
      assert is_pid(old_pid)
      Process.exit(old_pid, :kill)

      new_pid =
        wait_until(fn ->
          pid = Process.whereis(Dispatcher)
          assert is_pid(pid) and pid != old_pid
          pid
        end)

      # Reproduce an old caller that captured old_pid, then inserted its demand
      # marker after the replacement process created the same-named table.
      :ets.insert(:cympho_dispatcher_poll_demands, {:global, old_pid})
      :sys.suspend(new_pid)

      try do
        assert :ok = Dispatcher.poll_now()
        {:messages, messages} = Process.info(new_pid, :messages)
        assert Enum.count(messages, &(&1 == :demand_poll)) == 1
      after
        # The queued poll must not run for real as this test ends: turn dispatch
        # off, then let the Dispatcher drain its mailbox before the sandbox goes.
        env = Application.get_env(:cympho, :orchestrator, [])
        Application.put_env(:cympho, :orchestrator, Keyword.put(env, :enabled, false))
        :sys.resume(new_pid)
        _ = GenServer.call(new_pid, :state)
      end
    end

    test "a wake during an active poll queues exactly one final follow-up" do
      dispatcher = Process.whereis(Dispatcher)
      assert is_pid(dispatcher)
      handler_id = "dispatcher-during-poll-#{System.unique_integer([:positive])}"
      counter = :atomics.new(1, signed: false)

      :ok =
        :telemetry.attach(
          handler_id,
          [:cympho, :dispatcher, :poll],
          fn _event, _measurements, metadata, {pid, count} ->
            if metadata.company_id == nil do
              if :atomics.add_get(count, 1, 1) == 1, do: Dispatcher.poll_now()
              send(pid, :observed_global_poll)
            end
          end,
          {self(), counter}
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)
      assert :ok = Dispatcher.poll_now()
      assert_receive :observed_global_poll, 2_000
      assert_receive :observed_global_poll, 2_000
      refute_receive :observed_global_poll, 50
      assert :atomics.get(counter, 1) == 2
    end

    test "a demand wake after runtime enable restores periodic polling" do
      original = Application.get_env(:cympho, :orchestrator, [])
      Application.put_env(:cympho, :orchestrator, Keyword.put(original, :enabled, true))
      on_exit(fn -> Application.put_env(:cympho, :orchestrator, original) end)

      assert {:noreply, state} = Dispatcher.handle_info(:demand_poll, State.new())
      assert is_reference(state.poll_timer)
      assert is_integer(Process.read_timer(state.poll_timer))
      Process.cancel_timer(state.poll_timer)
    end

    test "burst wakeups enqueue one global poll and one poll per company" do
      pid = Process.whereis(Dispatcher)
      assert is_pid(pid)
      company_a = Ecto.UUID.generate()
      company_b = Ecto.UUID.generate()
      original = Application.get_env(:cympho, :orchestrator, [])
      Application.put_env(:cympho, :orchestrator, Keyword.put(original, :enabled, true))
      on_exit(fn -> Application.put_env(:cympho, :orchestrator, original) end)
      _ = Dispatcher.state()
      handler_id = "dispatcher-poll-burst-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:cympho, :dispatcher, :poll],
          fn _event, _measurements, metadata, test_pid ->
            send(test_pid, {:observed_poll, metadata.company_id})
          end,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)
      :sys.suspend(pid)

      try do
        for _ <- 1..100 do
          assert :ok = Dispatcher.poll_now()
          assert :ok = Dispatcher.poll_company(company_a)
          assert :ok = Dispatcher.poll_company(company_b)
        end

        {:messages, messages} = Process.info(pid, :messages)
        assert Enum.count(messages, &(&1 == :demand_poll)) == 1
        assert Enum.count(messages, &(&1 == {:poll_company, company_a})) == 1
        assert Enum.count(messages, &(&1 == {:poll_company, company_b})) == 1
      after
        :sys.resume(pid)
      end

      _ = Dispatcher.state()

      polls =
        for _ <- 1..3,
            do:
              (
                assert_receive {:observed_poll, company_id}
                company_id
              )

      assert Enum.sort(polls) == Enum.sort([nil, company_a, company_b])
      refute_received {:observed_poll, _}

      :sys.suspend(pid)

      try do
        for _ <- 1..20, do: assert(:ok = Dispatcher.poll_now())
        {:messages, messages} = Process.info(pid, :messages)
        assert Enum.count(messages, &(&1 == :demand_poll)) == 1
      after
        :sys.resume(pid)
      end

      _ = Dispatcher.state()
      assert_receive {:observed_poll, nil}
      refute_received {:observed_poll, _}
    end

    # Legacy direct :poll handling must also leave one periodic timer; normal
    # demand and periodic messages now have separate scheduling paths.
    test "handling :poll leaves exactly one armed timer" do
      {:noreply, first} = Dispatcher.handle_info(:poll, State.new())

      assert is_reference(first.poll_timer)
      assert is_integer(Process.read_timer(first.poll_timer))

      {:noreply, second} = Dispatcher.handle_info(:poll, first)

      refute second.poll_timer == first.poll_timer
      assert Process.read_timer(first.poll_timer) == false
      assert is_integer(Process.read_timer(second.poll_timer))
    end

    test "repeated on-demand polls never accumulate timers" do
      state =
        Enum.reduce(1..5, State.new(), fn _, acc ->
          {:noreply, next} = Dispatcher.handle_info(:poll, acc)
          next
        end)

      assert is_integer(Process.read_timer(state.poll_timer))

      # Nothing else is armed: draining the mailbox finds no stray :poll.
      refute_received :poll
    end
  end

  describe "goal runs" do
    setup %{company: company} do
      {:ok, goal} = Cympho.Goals.create_goal(%{title: "Hands-off goal", company_id: company.id})

      %{goal: goal}
    end

    test "candidate_ids/1 keeps goal tasks of a running run inside its limits", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      goal_task = goal_task!(company, goal)
      _run = goal_run!(company, goal)
      unique = System.unique_integer([:positive])

      {:ok, other_company} =
        Companies.create_company(%{
          name: "Other gate company #{unique}",
          slug: "other-gate-#{unique}"
        })

      {:ok, paused_goal} =
        Cympho.Goals.create_goal(%{title: "Other paused goal", company_id: other_company.id})

      _paused_run =
        goal_run!(other_company, paused_goal, %{status: :paused, paused_at: goal_run_now()})

      {:ok, no_run_goal} =
        Cympho.Goals.create_goal(%{title: "Other no-run goal", company_id: other_company.id})

      other_task = goal_task!(other_company, no_run_goal)
      assert other_task.id in Dispatcher.candidate_ids(other_company.id)

      ids = Dispatcher.candidate_ids(company.id)

      assert goal_task.id in ids
      assert issue.id in ids
      refute other_task.id in ids
    end

    test "candidate_ids/1 leaves out goal tasks of a paused run; goals with no run are unaffected",
         %{company: company, goal: goal, issue: issue} do
      goal_task = goal_task!(company, goal)
      _run = goal_run!(company, goal, %{status: :paused, paused_at: goal_run_now()})

      {:ok, other_goal} =
        Cympho.Goals.create_goal(%{title: "Goal with no run", company_id: company.id})

      other_task = goal_task!(company, other_goal)

      ids = Dispatcher.candidate_ids(company.id)

      refute goal_task.id in ids
      assert other_task.id in ids
      assert issue.id in ids
    end

    test "candidate_ids/1 leaves out goal tasks of an ended run until acknowledge/2", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      user = goal_run_owner!(company)
      goal_task = goal_task!(company, goal)
      planning = goal_task!(company, goal, %{origin_type: "backlog_planner"})

      run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :spend_limit,
          ended_at: goal_run_now(),
          planning_issue_id: planning.id
        })

      ids = Dispatcher.candidate_ids(company.id)
      refute planning.id in ids
      refute goal_task.id in ids
      assert issue.id in ids

      # acknowledge/2 asks the application Dispatcher for a company poll. Keep
      # dispatch off while that message is handled so no real session starts;
      # ensure Dispatcher is running and sandbox-allowed so Dispatcher.state/0
      # never fails with :noproc when no earlier test started it.
      orchestrator_env = Application.get_env(:cympho, :orchestrator, [])

      Application.put_env(
        :cympho,
        :orchestrator,
        Keyword.put(orchestrator_env, :enabled, false)
      )

      dispatcher = ensure_dispatcher_for_db_tests()
      Ecto.Adapters.SQL.Sandbox.allow(Cympho.Repo, self(), dispatcher)

      assert {:ok, _acknowledged} = GoalRuns.acknowledge(run, user)
      _ = Dispatcher.state()

      ids = Dispatcher.candidate_ids(company.id)
      refute planning.id in ids
      assert goal_task.id in ids
      assert issue.id in ids
    end

    test "candidate_ids/1 keeps the new running planner but not the ended run's planner", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      t = goal_run_now()
      old = goal_task!(company, goal, %{origin_type: "backlog_planner"})
      current = goal_task!(company, goal, %{origin_type: "backlog_planner"})

      goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :owner_stopped,
        planning_issue_id: old.id,
        started_at: DateTime.add(t, -120, :second),
        ended_at: DateTime.add(t, -90, :second),
        acknowledged_at: DateTime.add(t, -60, :second)
      })

      goal_run!(company, goal, %{started_at: t, planning_issue_id: current.id})

      ids = Dispatcher.candidate_ids(company.id)
      refute old.id in ids
      assert current.id in ids
      assert issue.id in ids
    end

    test "candidate_ids/1 excludes nothing for an ended run's nil planning pointer", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      t = goal_run_now()
      ordinary = goal_task!(company, goal)

      goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :owner_stopped,
        ended_at: t,
        acknowledged_at: t,
        planning_issue_id: nil
      })

      ids = Dispatcher.candidate_ids(company.id)
      assert ordinary.id in ids
      assert issue.id in ids
    end

    test "candidate_ids/1 uses the newest run by start time, never bypassed by UUID order", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      now = goal_run_now()
      older_id = "ffffffff-ffff-4fff-8fff-ffffffffffff"
      newer_id = "00000000-0000-4000-8000-000000000001"

      closed_goal_task = goal_task!(company, goal)

      _older_acknowledged =
        goal_run!(company, goal, %{
          id: older_id,
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(now, -120, :second),
          ended_at: DateTime.add(now, -90, :second),
          acknowledged_at: DateTime.add(now, -80, :second)
        })

      _newer_paused =
        goal_run!(company, goal, %{
          id: newer_id,
          status: :paused,
          started_at: DateTime.add(now, -60, :second),
          paused_at: DateTime.add(now, -30, :second)
        })

      ids = Dispatcher.candidate_ids(company.id)

      refute closed_goal_task.id in ids
      assert issue.id in ids
    end

    test "candidate_ids/1 leaves out goal tasks of a running run past its stop date", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      goal_task = goal_task!(company, goal)
      _run = goal_run!(company, goal, %{stop_on: DateTime.add(goal_run_now(), -60, :second)})

      ids = Dispatcher.candidate_ids(company.id)

      refute goal_task.id in ids
      assert issue.id in ids
    end

    test "candidate_ids/1 leaves out goal tasks of a running run at its run total", %{
      company: company,
      goal: goal,
      agent: agent,
      issue: issue
    } do
      goal_task = goal_task!(company, goal)

      _run =
        goal_run!(company, goal, %{
          started_at: DateTime.add(goal_run_now(), -3600, :second),
          max_runs: 2
        })

      _ = agent_run!(agent, goal_task)
      assert goal_task.id in Dispatcher.candidate_ids(company.id)

      _ = agent_run!(agent, goal_task)
      ids = Dispatcher.candidate_ids(company.id)

      refute goal_task.id in ids
      assert issue.id in ids
    end

    test "candidate_ids/1 leaves out goal tasks of a running run at its spend limit", %{
      company: company,
      goal: goal,
      agent: agent,
      issue: issue
    } do
      goal_task = goal_task!(company, goal)

      _run =
        goal_run!(company, goal, %{
          started_at: DateTime.add(goal_run_now(), -3600, :second),
          spend_limit_usd: Decimal.new("5")
        })

      _ = spend!(goal_task, agent, "4.99")
      assert goal_task.id in Dispatcher.candidate_ids(company.id)

      _ = spend!(goal_task, agent, "0.01")
      ids = Dispatcher.candidate_ids(company.id)

      refute goal_task.id in ids
      assert issue.id in ids
    end

    test "candidate_ids/1 gates a blocked task with a pending wake and an ended run's planner with no goal",
         %{company: company, goal: goal, agent: agent, issue: issue} do
      blocked =
        goal_task!(company, goal, %{
          status: :blocked,
          assignee_id: agent.id,
          assigned_role: "engineer"
        })

      {:ok, _wake} =
        Cympho.Wakes.do_wake_agent(
          agent.id,
          blocked.id,
          "escalation_from_subordinate",
          "system",
          nil,
          %{}
        )

      planner = goal_task!(company, goal, %{goal_id: nil})

      ids = Dispatcher.candidate_ids(company.id)
      assert blocked.id in ids
      assert planner.id in ids

      _run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :owner_stopped,
          ended_at: goal_run_now(),
          planning_issue_id: planner.id
        })

      ids = Dispatcher.candidate_ids(company.id)
      refute blocked.id in ids
      refute planner.id in ids
      assert issue.id in ids
    end

    test "a running run of 2 seats caps its company at 3 concurrent runs; after it ends the default cap applies",
         %{company: company, goal: goal} do
      goal_run_suspend_app_dispatcher!()

      # Room for 10 runs on the node, so the company cap is what binds.
      # The module setup's on_exit restores the original orchestrator env.
      orchestrator_env = Application.get_env(:cympho, :orchestrator, [])

      Application.put_env(
        :cympho,
        :orchestrator,
        Keyword.put(orchestrator_env, :max_concurrent_agents, 10)
      )

      run = goal_run!(company, goal, %{max_agents: 2})
      # Five more dispatchable tasks, each with its own idle agent. With the
      # setup issue that makes six; none of them is under the goal.
      for n <- 1..5, do: goal_run_cap_work!(company, n)
      mocks = goal_run_cap_mocks(self())

      state =
        with_mocks(mocks) do
          assert {:noreply, %State{} = state} =
                   Dispatcher.handle_info({:poll_company, company.id}, State.new())

          assert length(collect_dispatched([])) == 3
          assert MapSet.size(state.running_issue_ids) == 3

          # While the run still runs, a later global poll admits nothing more:
          # the three running sessions count against the cap on every poll.
          assert {:noreply, %State{} = state} = Dispatcher.handle_info(:demand_poll, state)
          assert collect_dispatched([]) == []
          assert MapSet.size(state.running_issue_ids) == 3
          state
        end

      # Spec 5.4: the run never mutates governance_config.
      assert Cympho.Repo.reload!(company).governance_config == company.governance_config

      # Outside the mocks, so finish/2 runs with the real modules.
      assert {:ok, _ended} = GoalRuns.finish(run, :owner_stopped)

      with_mocks(mocks) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, state)

        # Today's default company cap: half of max_concurrent_agents (10).
        assert length(collect_dispatched([])) == 2
        assert MapSet.size(state.running_issue_ids) == 5
      end
    end

    test "a company without a run keeps its cap while another company has a running run", %{
      company: company,
      goal: goal
    } do
      goal_run_suspend_app_dispatcher!()

      orchestrator_env = Application.get_env(:cympho, :orchestrator, [])

      Application.put_env(
        :cympho,
        :orchestrator,
        Keyword.put(orchestrator_env, :max_concurrent_agents, 10)
      )

      _run = goal_run!(company, goal, %{max_agents: 2})
      for n <- 1..5, do: goal_run_cap_work!(company, n)
      unique = System.unique_integer([:positive])

      {:ok, other_company} =
        Companies.create_company(%{
          name: "No-run cap company #{unique}",
          slug: "no-run-cap-#{unique}"
        })

      other_ids =
        for n <- 1..6, do: goal_run_cap_work!(other_company, n).id

      with_mocks(goal_run_cap_mocks(self())) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, other_company.id}, State.new())

        dispatched = collect_dispatched([])
        assert length(dispatched) == 5
        assert Enum.all?(dispatched, &(&1 in other_ids))
        assert MapSet.size(state.running_issue_ids) == 5

        # Five node slots remain, so only this company's run cap can bind at three.
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, state)

        dispatched = collect_dispatched([])
        assert length(dispatched) == 3
        refute Enum.any?(dispatched, &(&1 in other_ids))
        assert MapSet.size(state.running_issue_ids) == 8
      end
    end

    test "a running cap replaces a lower company cap; a paused run keeps the configured cap" do
      goal_run_suspend_app_dispatcher!()

      orchestrator_env = Application.get_env(:cympho, :orchestrator, [])

      Application.put_env(
        :cympho,
        :orchestrator,
        Keyword.put(orchestrator_env, :max_concurrent_agents, 10)
      )

      # Separate companies and fresh States isolate the running and paused cases.
      for {status, expected} <- [{:running, 2}, {:paused, 1}] do
        unique = System.unique_integer([:positive])

        {:ok, company} =
          Companies.create_company(%{
            name: "Lower cap company #{unique}",
            slug: "lower-cap-#{unique}",
            governance_config: %{"limits" => %{"max_concurrent_runs" => 1}}
          })

        {:ok, goal} =
          Cympho.Goals.create_goal(%{title: "Lower cap goal", company_id: company.id})

        _run =
          goal_run!(company, goal, %{
            status: status,
            paused_at: if(status == :paused, do: goal_run_now()),
            max_agents: 1
          })

        # All tasks are outside the goal; the closed-goal gate cannot hide them.
        for n <- 1..4, do: goal_run_cap_work!(company, n)

        with_mocks(goal_run_cap_mocks(self())) do
          assert {:noreply, %State{} = state} =
                   Dispatcher.handle_info({:poll_company, company.id}, State.new())

          assert length(collect_dispatched([])) == expected
          assert MapSet.size(state.running_issue_ids) == expected
        end
      end
    end

    test "two goal tasks with one remaining run slot start only one in a poll", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      goal_run_suspend_app_dispatcher!()

      orchestrator_env = Application.get_env(:cympho, :orchestrator, [])

      Application.put_env(
        :cympho,
        :orchestrator,
        Keyword.put(orchestrator_env, :max_concurrent_agents, 10)
      )

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()

      t = goal_run_now()

      _run =
        goal_run!(company, goal, %{
          max_runs: 2,
          max_agents: 5,
          started_at: DateTime.add(t, -3600, :second)
        })

      {agent_a, task_a} = goal_run_task_for_agent!(company, goal, "Slot A", priority: "critical")
      {_agent_b, task_b} = goal_run_task_for_agent!(company, goal, "Slot B", priority: "low")

      _ = agent_run!(agent_a, task_a, %{started_at: DateTime.add(t, -3600, :second)})

      _ =
        agent_run!(agent_a, task_a, %{
          started_at: DateTime.add(t, -7200, :second),
          completed_at: DateTime.add(t, -7100, :second)
        })

      _ = agent_run!(agent_a, task_a, %{status: "cancelled", started_at: nil, completed_at: nil})

      {:ok, open_goal} =
        Cympho.Goals.create_goal(%{title: "Acknowledged goal", company_id: company.id})

      for g <- [goal, open_goal] do
        goal_run!(company, g, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -7200, :second),
          ended_at: DateTime.add(t, -3700, :second),
          acknowledged_at: DateTime.add(t, -3650, :second)
        })
      end

      {_agent_c, task_c} =
        goal_run_task_for_agent!(company, open_goal, "Slot C", priority: "high")

      {_agent_d, task_d} =
        goal_run_task_for_agent!(company, open_goal, "Slot D", priority: "high")

      state =
        with_mocks(goal_run_cap_mocks(self())) do
          assert {:noreply, %State{} = state} =
                   Dispatcher.handle_info({:poll_company, company.id}, State.new())

          assert Enum.sort(collect_dispatched([])) == Enum.sort([task_a.id, task_c.id, task_d.id])
          state
        end

      assert MapSet.equal?(state.running_issue_ids, MapSet.new([task_a.id, task_c.id, task_d.id]))
      assert Cympho.Repo.get!(Cympho.Issues.Issue, task_b.id).status == :todo
      assert Map.get(state.retry_attempts, task_b.id) == nil
    end

    test "a pending run row without started_at counts toward remaining slots across polls", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      goal_run_suspend_app_dispatcher!()

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()
      t = goal_run_now()

      _run =
        goal_run!(company, goal, %{
          max_runs: 1,
          started_at: DateTime.add(t, -3600, :second)
        })

      {agent_a, task_a} = goal_run_task_for_agent!(company, goal, "Pending blocks")

      _pending =
        agent_run!(agent_a, task_a, %{status: "pending", started_at: nil, completed_at: nil})

      # closed_goal_ids_query/0 counts started runs, so the task still appears in
      # candidate_ids/1; poll admission holds the remaining-slot boundary.
      assert task_a.id in Dispatcher.candidate_ids(company.id)

      state =
        with_mocks(goal_run_cap_mocks(self())) do
          assert {:noreply, %State{} = state} =
                   Dispatcher.handle_info({:poll_company, company.id}, State.new())

          assert collect_dispatched([]) == []
          refute :meck.called(Runtime, :dispatchable?, [:_, :_])
          state
        end

      assert Cympho.Repo.get!(Cympho.Issues.Issue, task_a.id).status == :todo
      assert Map.get(state.retry_attempts, task_a.id) == nil
    end

    test "an accepted start creating a pending run row is not double-subtracted across consecutive polls",
         %{company: company, goal: goal, issue: issue} do
      goal_run_suspend_app_dispatcher!()

      orchestrator_env = Application.get_env(:cympho, :orchestrator, [])

      Application.put_env(
        :cympho,
        :orchestrator,
        Keyword.put(orchestrator_env, :max_concurrent_agents, 10)
      )

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()
      t = goal_run_now()

      _run =
        goal_run!(company, goal, %{
          max_runs: 2,
          max_agents: 5,
          started_at: DateTime.add(t, -3600, :second)
        })

      {agent_1, task_1} = goal_run_task_for_agent!(company, goal, "Poll 1")
      test_pid = self()
      {:ok, supervisor} = ExUnit.fetch_test_supervisor()

      mocks = [
        {Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Orchestrator, [],
         [
           start_and_run: fn checked_out, agent_id ->
             refute Cympho.Repo.in_transaction?()
             # A newly created Orchestrator inserts a pending row before start returns.
             pending_agent =
               if agent_id == agent_1.id,
                 do: agent_1,
                 else: Cympho.Repo.get!(Cympho.Agents.Agent, agent_id)

             _ =
               agent_run!(pending_agent, checked_out, %{
                 status: "pending",
                 started_at: nil,
                 completed_at: nil
               })

             pid = goal_run_controller!(supervisor)
             send(test_pid, {:dispatched, checked_out.id})
             {:ok, pid}
           end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]

      state =
        with_mocks(mocks) do
          assert {:noreply, %State{} = state} =
                   Dispatcher.handle_info({:poll_company, company.id}, State.new())

          assert collect_dispatched([]) == [task_1.id]
          state
        end

      {_agent_2, task_2} = goal_run_task_for_agent!(company, goal, "Poll 2")

      state =
        with_mocks(mocks) do
          assert {:noreply, %State{} = state} =
                   Dispatcher.handle_info({:poll_company, company.id}, state)

          # Poll 1's pending row leaves 1 of 2 slots; Poll 2 must not subtract it twice.
          assert collect_dispatched([]) == [task_2.id]
          state
        end

      assert MapSet.size(state.running_issue_ids) == 2

      {_agent_3, task_3} = goal_run_task_for_agent!(company, goal, "Poll 3 blocked")

      with_mocks(mocks) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, state)

        assert collect_dispatched([]) == []
        assert Cympho.Repo.get!(Cympho.Issues.Issue, task_3.id).status == :todo
        assert Map.get(state.retry_attempts, task_3.id) == nil
      end
    end

    test "an accepted start creating a pending run row is not double-subtracted within one poll",
         %{company: company, goal: goal, issue: issue} do
      goal_run_suspend_app_dispatcher!()

      orchestrator_env = Application.get_env(:cympho, :orchestrator, [])

      Application.put_env(
        :cympho,
        :orchestrator,
        Keyword.put(orchestrator_env, :max_concurrent_agents, 10)
      )

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()
      t = goal_run_now()

      _run =
        goal_run!(company, goal, %{
          max_runs: 2,
          max_agents: 5,
          started_at: DateTime.add(t, -3600, :second)
        })

      {_agent_1, task_1} =
        goal_run_task_for_agent!(company, goal, "Same poll 1", priority: "critical")

      {_agent_2, task_2} =
        goal_run_task_for_agent!(company, goal, "Same poll 2", priority: "high")

      {_agent_3, task_3} = goal_run_task_for_agent!(company, goal, "Same poll 3", priority: "low")
      test_pid = self()
      {:ok, supervisor} = ExUnit.fetch_test_supervisor()

      mocks = [
        {Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Orchestrator, [],
         [
           start_and_run: fn checked_out, agent_id ->
             refute Cympho.Repo.in_transaction?()
             pending_agent = Cympho.Repo.get!(Cympho.Agents.Agent, agent_id)

             _ =
               agent_run!(pending_agent, checked_out, %{
                 status: "pending",
                 started_at: nil,
                 completed_at: nil
               })

             pid = goal_run_controller!(supervisor)
             send(test_pid, {:dispatched, checked_out.id})
             {:ok, pid}
           end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]

      state =
        with_mocks(mocks) do
          assert {:noreply, %State{} = state} =
                   Dispatcher.handle_info({:poll_company, company.id}, State.new())

          assert collect_dispatched([]) == [task_1.id, task_2.id]
          state
        end

      assert MapSet.size(state.running_issue_ids) == 2
      assert Cympho.Repo.get!(Cympho.Issues.Issue, task_3.id).status == :todo
      assert Map.get(state.retry_attempts, task_3.id) == nil

      with_mocks(mocks) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, state)

        assert collect_dispatched([]) == []
        assert Cympho.Repo.get!(Cympho.Issues.Issue, task_3.id).status == :todo
        assert Map.get(state.retry_attempts, task_3.id) == nil
      end
    end

    test "a failed Orchestrator start does not consume the poll slot", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      goal_run_suspend_app_dispatcher!()

      orchestrator_env = Application.get_env(:cympho, :orchestrator, [])

      Application.put_env(
        :cympho,
        :orchestrator,
        Keyword.put(orchestrator_env, :max_concurrent_agents, 10)
      )

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()
      t = goal_run_now()

      _run =
        goal_run!(company, goal, %{
          max_runs: 1,
          max_agents: 5,
          started_at: DateTime.add(t, -3600, :second)
        })

      {_agent_1, task_1} =
        goal_run_task_for_agent!(company, goal, "Failing start", priority: "critical")

      {_agent_2, task_2} =
        goal_run_task_for_agent!(company, goal, "Backup start", priority: "low")

      task_1_id = task_1.id
      test_pid = self()
      {:ok, supervisor} = ExUnit.fetch_test_supervisor()

      mocks = [
        {Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Orchestrator, [],
         [
           start_and_run: fn
             %{id: ^task_1_id}, _agent_id ->
               {:error, :start_failed}

             checked_out, _agent_id ->
               refute Cympho.Repo.in_transaction?()
               pid = goal_run_controller!(supervisor)
               send(test_pid, {:dispatched, checked_out.id})
               {:ok, pid}
           end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]

      with_mocks(mocks) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, State.new())

        assert collect_dispatched([]) == [task_2.id]
        assert MapSet.equal?(state.running_issue_ids, MapSet.new([task_2.id]))
        assert Cympho.Repo.get!(Cympho.Issues.Issue, task_1.id).status == :todo
      end
    end

    test "locked checkout recheck quietly skips without retry strike if Pause wins after candidate_query/1",
         %{company: company, goal: goal, issue: issue} do
      goal_run_suspend_app_dispatcher!()

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()
      user = goal_run_owner!(company)

      run = goal_run!(company, goal, %{max_runs: 3})
      {_agent, task} = goal_run_task_for_agent!(company, goal, "Paused before checkout")

      Process.put(:race_pause_done, false)

      mocks = [
        {Runtime, [],
         [
           dispatchable?: fn _issue, _agent ->
             unless Process.get(:race_pause_done) do
               Process.put(:race_pause_done, true)
               {:ok, _paused} = GoalRuns.pause(run, user)
             end

             :ok
           end
         ]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Issues, [:passthrough],
         [checkout_issue: fn _, _, _ -> flunk("must not checkout after refusal") end]},
        {Orchestrator, [],
         [
           start_and_run: fn _checked_out, _agent_id -> flunk("must not start after Pause") end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]

      with_mocks(mocks) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, State.new())

        assert collect_dispatched([]) == []
        assert Cympho.Repo.get!(Cympho.Issues.Issue, task.id).status == :todo
        assert Map.get(state.retry_attempts, task.id) == nil
        assert Process.get(:race_pause_done)
      end
    end

    test "locked checkout recheck quietly skips without retry strike if Stop wins after candidate_query/1",
         %{company: company, goal: goal, issue: issue} do
      goal_run_suspend_app_dispatcher!()

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()
      user = goal_run_owner!(company)

      run = goal_run!(company, goal, %{max_runs: 3})
      {_agent, task} = goal_run_task_for_agent!(company, goal, "Stopped before checkout")

      Process.put(:race_stop_done, false)

      mocks = [
        {Runtime, [],
         [
           dispatchable?: fn _issue, _agent ->
             unless Process.get(:race_stop_done) do
               Process.put(:race_stop_done, true)
               {:ok, _ended} = GoalRuns.stop(run, user)
             end

             :ok
           end
         ]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Issues, [:passthrough],
         [checkout_issue: fn _, _, _ -> flunk("must not checkout after refusal") end]},
        {Orchestrator, [],
         [
           start_and_run: fn _checked_out, _agent_id -> flunk("must not start after Stop") end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]

      with_mocks(mocks) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, State.new())

        assert collect_dispatched([]) == []
        assert Cympho.Repo.get!(Cympho.Issues.Issue, task.id).status == :todo
        assert Map.get(state.retry_attempts, task.id) == nil
        assert Process.get(:race_stop_done)
      end
    end

    for scenario <- [:acknowledged, :newer_run, :nil_goal] do
      @tag ended_planner_case: scenario
      test "locked checkout skips the ended planning task: #{scenario}", %{
        company: company,
        goal: goal,
        issue: issue,
        ended_planner_case: scenario
      } do
        goal_run_suspend_app_dispatcher!()
        user = goal_run_owner!(company)

        task =
          if scenario == :nil_goal do
            assert is_nil(issue.goal_id)
            issue
          else
            {:ok, attached} = Issues.update_issue(issue, %{goal_id: goal.id})
            attached
          end

        t = goal_run_now()

        run =
          goal_run!(company, goal, %{
            started_at: DateTime.add(t, -120, :second),
            planning_issue_id: task.id
          })

        calls = make_ref()

        mocks = [
          {Runtime, [],
           [
             dispatchable?: fn candidate, _agent ->
               assert candidate.id == task.id
               count = Process.get(calls, 0) + 1
               Process.put(calls, count)

               if count == 2 do
                 # Selection already ran. Leave the issue open as after a missed cleanup.
                 {1, [ended]} =
                   Repo.update_all(
                     from(r in Cympho.GoalRuns.GoalRun,
                       where: r.id == ^run.id and r.status == :running,
                       select: r
                     ),
                     set: [
                       status: :ended,
                       stop_reason: :owner_stopped,
                       ended_at: DateTime.add(t, -1, :second)
                     ]
                   )

                 if scenario != :nil_goal,
                   do: assert({:ok, _} = GoalRuns.acknowledge(ended, user))

                 if scenario == :newer_run, do: goal_run!(company, goal, %{started_at: t})
               end

               :ok
             end
           ]},
          {Cympho.RuntimeAdmission, [:passthrough],
           [snapshot: fn _server -> goal_run_open_admission() end]},
          {Issues, [:passthrough],
           [checkout_issue: fn _, _, _ -> flunk("must not checkout after refusal") end]},
          {Orchestrator, [],
           [
             start_and_run: fn _, _ -> flunk("must not start the ended planner") end,
             whereis: fn _ -> nil end,
             stop: fn _, _ -> :ok end
           ]}
        ]

        with_mocks(mocks) do
          assert {:noreply, state} =
                   Dispatcher.handle_info({:poll_company, company.id}, State.new())

          assert Process.get(calls) == 2
          assert collect_dispatched([]) == []
          assert MapSet.size(state.running_issue_ids) == 0
          refute Map.has_key?(state.retry_attempts, task.id)
          fields = [:status, :goal_id, :assignee_id, :checked_out_at, :checkout_run_id]
          assert Map.take(Cympho.Repo.reload!(task), fields) == Map.take(task, fields)
        end
      end
    end

    test "locked checkout recheck skips without checkout if a goal_id: nil task moves to a closed goal before checkout",
         %{company: company, issue: issue} do
      goal_run_suspend_app_dispatcher!()

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()

      {:ok, closed_goal} =
        Cympho.Goals.create_goal(%{title: "Closed target goal", company_id: company.id})

      _run = goal_run!(company, closed_goal, %{status: :paused, paused_at: goal_run_now()})

      {:ok, detached_agent} =
        Agents.create_agent(%{
          name: "Nil goal engineer",
          role: "engineer",
          status: :idle,
          company_id: company.id,
          adapter: :claude_code
        })

      {:ok, task} =
        Issues.create_issue(%{
          title: "Nil goal before checkout",
          status: :todo,
          company_id: company.id,
          assignee_id: detached_agent.id,
          assigned_role: "engineer"
        })

      assert is_nil(task.goal_id)
      Process.put(:race_nil_goal_moved, false)

      mocks = [
        {Runtime, [],
         [
           dispatchable?: fn _issue, _agent ->
             unless Process.get(:race_nil_goal_moved) do
               Process.put(:race_nil_goal_moved, true)
               {:ok, _moved} = Issues.update_issue(task, %{goal_id: closed_goal.id})
             end

             :ok
           end
         ]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Issues, [:passthrough],
         [checkout_issue: fn _, _, _ -> flunk("must not checkout after refusal") end]},
        {Orchestrator, [],
         [
           start_and_run: fn _checked_out, _agent_id ->
             flunk("must not start after moving to a closed goal")
           end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]

      with_mocks(mocks) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, State.new())

        assert collect_dispatched([]) == []
        reloaded = Cympho.Repo.get!(Cympho.Issues.Issue, task.id)
        assert reloaded.status == :todo
        assert reloaded.goal_id == closed_goal.id
        refute Enum.any?(Cympho.Activities.list_activities(task.id), &(&1.action == "assigned"))
        assert Map.get(state.retry_attempts, task.id) == nil
      end
    end

    test "locked checkout recheck skips without checkout if a goal task moves to a closed goal before checkout",
         %{company: company, goal: goal, issue: issue} do
      goal_run_suspend_app_dispatcher!()

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()
      _open_run = goal_run!(company, goal, %{max_runs: 3})

      {:ok, closed_goal} =
        Cympho.Goals.create_goal(%{title: "Ended closed target goal", company_id: company.id})

      _closed_run =
        goal_run!(company, closed_goal, %{
          status: :ended,
          stop_reason: :deadline,
          ended_at: goal_run_now()
        })

      {_agent, task} = goal_run_task_for_agent!(company, goal, "Moved before checkout")
      Process.put(:race_goal_moved, false)

      mocks = [
        {Runtime, [],
         [
           dispatchable?: fn _issue, _agent ->
             unless Process.get(:race_goal_moved) do
               Process.put(:race_goal_moved, true)
               {:ok, _moved} = Issues.update_issue(task, %{goal_id: closed_goal.id})
             end

             :ok
           end
         ]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Issues, [:passthrough],
         [checkout_issue: fn _, _, _ -> flunk("must not checkout after refusal") end]},
        {Orchestrator, [],
         [
           start_and_run: fn _checked_out, _agent_id ->
             flunk("must not start after moving to a closed goal")
           end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]

      with_mocks(mocks) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, State.new())

        assert collect_dispatched([]) == []
        reloaded = Cympho.Repo.get!(Cympho.Issues.Issue, task.id)
        assert reloaded.status == :todo
        assert reloaded.goal_id == closed_goal.id
        refute Enum.any?(Cympho.Activities.list_activities(task.id), &(&1.action == "assigned"))
        assert Map.get(state.retry_attempts, task.id) == nil
      end
    end

    test "fresh pending consumption after the poll allowance quietly blocks checkout", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      goal_run_suspend_app_dispatcher!()

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()
      t = goal_run_now()

      _run =
        goal_run!(company, goal, %{
          max_runs: 1,
          started_at: DateTime.add(t, -3600, :second),
          stop_on: DateTime.add(t, 86_400, :second),
          spend_limit_usd: Decimal.new("1500")
        })

      {agent, task} = goal_run_task_for_agent!(company, goal, "Fresh pending limit")
      assert agent.status == :idle
      assert agent.governance_status == "active"
      checks = make_ref()
      Process.put(checks, {0, 0})

      mocks = [
        {Runtime, [],
         [
           dispatchable?: fn candidate, _agent ->
             assert candidate.id == task.id
             {calls, mutations} = Process.get(checks)
             calls = calls + 1

             if calls == 2 do
               _ =
                 agent_run!(agent, task, %{status: "pending", started_at: nil, completed_at: nil})

               Process.put(checks, {calls, mutations + 1})
             else
               Process.put(checks, {calls, mutations})
             end

             :ok
           end
         ]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Issues, [:passthrough],
         [checkout_issue: fn _, _, _ -> flunk("must not checkout after refusal") end]},
        {Orchestrator, [],
         [
           start_and_run: fn _, _ -> flunk("must not start after fresh run exhaustion") end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]

      with_mocks(mocks) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, State.new())

        assert Process.get(checks) == {2, 1}
        assert collect_dispatched([]) == []
        assert MapSet.size(state.running_issue_ids) == 0
        reloaded = Cympho.Repo.get!(Cympho.Issues.Issue, task.id)
        assert reloaded.status == :todo
        fields = [:checked_out_at, :started_at, :checkout_run_id, :assignee_id, :assigned_role]
        assert Map.take(reloaded, fields) == Map.take(task, fields)
        assert Map.get(state.retry_attempts, task.id) == nil
      end
    end

    test "a deadline moved past after the poll allowance quietly blocks checkout", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      goal_run_suspend_app_dispatcher!()

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()
      t = goal_run_now()

      run =
        goal_run!(company, goal, %{
          max_runs: 100,
          started_at: DateTime.add(t, -3600, :second),
          stop_on: DateTime.add(t, 86_400, :second),
          spend_limit_usd: Decimal.new("1500")
        })

      {agent, task} = goal_run_task_for_agent!(company, goal, "Fresh deadline")
      assert agent.status == :idle
      assert agent.governance_status == "active"
      checks = make_ref()
      Process.put(checks, {0, 0})

      mocks = [
        {Runtime, [],
         [
           dispatchable?: fn candidate, _agent ->
             assert candidate.id == task.id
             {calls, mutations} = Process.get(checks)
             calls = calls + 1

             if calls == 2 do
               run
               |> Ecto.Changeset.change(stop_on: DateTime.add(goal_run_now(), -60, :second))
               |> Cympho.Repo.update!()

               Process.put(checks, {calls, mutations + 1})
             else
               Process.put(checks, {calls, mutations})
             end

             :ok
           end
         ]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Issues, [:passthrough],
         [checkout_issue: fn _, _, _ -> flunk("must not checkout after refusal") end]},
        {Orchestrator, [],
         [
           start_and_run: fn _, _ -> flunk("must not start after fresh deadline exhaustion") end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]

      with_mocks(mocks) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, State.new())

        assert Process.get(checks) == {2, 1}
        assert collect_dispatched([]) == []
        assert MapSet.size(state.running_issue_ids) == 0
        reloaded = Cympho.Repo.get!(Cympho.Issues.Issue, task.id)
        assert reloaded.status == :todo
        fields = [:checked_out_at, :started_at, :checkout_run_id, :assignee_id, :assigned_role]
        assert Map.take(reloaded, fields) == Map.take(task, fields)
        assert Map.get(state.retry_attempts, task.id) == nil
      end
    end

    test "spend reaching its limit after the poll allowance quietly blocks checkout", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      goal_run_suspend_app_dispatcher!()

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()
      t = goal_run_now()

      _run =
        goal_run!(company, goal, %{
          max_runs: 100,
          started_at: DateTime.add(t, -3600, :second),
          stop_on: DateTime.add(t, 86_400, :second),
          spend_limit_usd: Decimal.new("5")
        })

      {agent, task} = goal_run_task_for_agent!(company, goal, "Fresh spend limit")
      assert agent.status == :idle
      assert agent.governance_status == "active"
      checks = make_ref()
      Process.put(checks, {0, 0})

      mocks = [
        {Runtime, [],
         [
           dispatchable?: fn candidate, _agent ->
             assert candidate.id == task.id
             {calls, mutations} = Process.get(checks)
             calls = calls + 1

             if calls == 2 do
               _ = spend!(task, agent, "5")
               Process.put(checks, {calls, mutations + 1})
             else
               Process.put(checks, {calls, mutations})
             end

             :ok
           end
         ]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Issues, [:passthrough],
         [checkout_issue: fn _, _, _ -> flunk("must not checkout after refusal") end]},
        {Orchestrator, [],
         [
           start_and_run: fn _, _ -> flunk("must not start after fresh spend exhaustion") end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]

      with_mocks(mocks) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, State.new())

        assert Process.get(checks) == {2, 1}
        assert collect_dispatched([]) == []
        assert MapSet.size(state.running_issue_ids) == 0
        reloaded = Cympho.Repo.get!(Cympho.Issues.Issue, task.id)
        assert reloaded.status == :todo
        fields = [:checked_out_at, :started_at, :checkout_run_id, :assignee_id, :assigned_role]
        assert Map.take(reloaded, fields) == Map.take(task, fields)
        assert Map.get(state.retry_attempts, task.id) == nil
      end
    end

    test "status termination after the second runtime check quietly blocks checkout", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      goal_run_suspend_app_dispatcher!()

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()
      t = goal_run_now()

      _run =
        goal_run!(company, goal, %{
          max_runs: 100,
          started_at: DateTime.add(t, -3600, :second),
          stop_on: DateTime.add(t, 86_400, :second),
          spend_limit_usd: Decimal.new("1500")
        })

      {agent, task} = goal_run_task_for_agent!(company, goal, "Status terminated")
      assert agent.status == :idle
      assert agent.governance_status == "active"
      checks = make_ref()
      Process.put(checks, {0, 0})

      mocks = [
        {Runtime, [],
         [
           dispatchable?: fn candidate, _agent ->
             assert candidate.id == task.id
             {calls, mutations} = Process.get(checks)
             calls = calls + 1

             if calls == 2 do
               agent |> Ecto.Changeset.change(status: :terminated) |> Cympho.Repo.update!()
               Process.put(checks, {calls, mutations + 1})
             else
               Process.put(checks, {calls, mutations})
             end

             :ok
           end
         ]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Issues, [:passthrough],
         [checkout_issue: fn _, _, _ -> flunk("must not checkout after refusal") end]},
        {Orchestrator, [],
         [
           start_and_run: fn _, _ -> flunk("must not start a status-terminated agent") end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]

      with_mocks(mocks) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, State.new())

        assert Process.get(checks) == {2, 1}
        assert collect_dispatched([]) == []
        assert MapSet.size(state.running_issue_ids) == 0
        reloaded_agent = Cympho.Repo.get!(Cympho.Agents.Agent, agent.id)
        assert reloaded_agent.status == :terminated
        assert reloaded_agent.governance_status == "active"
        reloaded = Cympho.Repo.get!(Cympho.Issues.Issue, task.id)
        assert reloaded.status == :todo
        fields = [:checked_out_at, :started_at, :checkout_run_id, :assignee_id, :assigned_role]
        assert Map.take(reloaded, fields) == Map.take(task, fields)
        assert Map.get(state.retry_attempts, task.id) == nil
      end
    end

    test "governance termination after the second runtime check quietly blocks checkout", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      goal_run_suspend_app_dispatcher!()

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()
      t = goal_run_now()

      _run =
        goal_run!(company, goal, %{
          max_runs: 100,
          started_at: DateTime.add(t, -3600, :second),
          stop_on: DateTime.add(t, 86_400, :second),
          spend_limit_usd: Decimal.new("1500")
        })

      {agent, task} = goal_run_task_for_agent!(company, goal, "Governance terminated")
      assert agent.status == :idle
      assert agent.governance_status == "active"
      checks = make_ref()
      Process.put(checks, {0, 0})

      mocks = [
        {Runtime, [],
         [
           dispatchable?: fn candidate, _agent ->
             assert candidate.id == task.id
             {calls, mutations} = Process.get(checks)
             calls = calls + 1

             if calls == 2 do
               agent
               |> Ecto.Changeset.change(governance_status: "terminated")
               |> Cympho.Repo.update!()

               Process.put(checks, {calls, mutations + 1})
             else
               Process.put(checks, {calls, mutations})
             end

             :ok
           end
         ]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Issues, [:passthrough],
         [checkout_issue: fn _, _, _ -> flunk("must not checkout after refusal") end]},
        {Orchestrator, [],
         [
           start_and_run: fn _, _ -> flunk("must not start a governance-terminated agent") end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]

      with_mocks(mocks) do
        assert {:noreply, %State{} = state} =
                 Dispatcher.handle_info({:poll_company, company.id}, State.new())

        assert Process.get(checks) == {2, 1}
        assert collect_dispatched([]) == []
        assert MapSet.size(state.running_issue_ids) == 0
        reloaded_agent = Cympho.Repo.get!(Cympho.Agents.Agent, agent.id)
        assert reloaded_agent.status == :idle
        assert reloaded_agent.governance_status == "terminated"
        reloaded = Cympho.Repo.get!(Cympho.Issues.Issue, task.id)
        assert reloaded.status == :todo
        fields = [:checked_out_at, :started_at, :checkout_run_id, :assignee_id, :assigned_role]
        assert Map.take(reloaded, fields) == Map.take(task, fields)
        assert Map.get(state.retry_attempts, task.id) == nil
      end
    end

    test "goal checkout locks company, run, agent and issue before checkout repeats its locks", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      goal_run_suspend_app_dispatcher!()

      issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()
      t = goal_run_now()

      {:ok, agent} =
        Agents.create_agent(%{
          name: "Goal CEO Lock order",
          role: :ceo,
          status: :idle,
          company_id: company.id,
          adapter: :claude_code
        })

      # A real planning task: the selected CEO holds it with the planner's identity (D116).
      task =
        goal_task!(company, goal, %{
          title: "Mission Planning",
          status: :todo,
          assignee_id: agent.id,
          assigned_role: "ceo",
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      assert {:ok, %{id: selected_id}} = GoalRuns.ceo(company.id)
      assert selected_id == agent.id

      _run =
        goal_run!(company, goal, %{
          planning_issue_id: task.id,
          max_runs: 100,
          started_at: DateTime.add(t, -3600, :second),
          stop_on: DateTime.add(t, 86_400, :second),
          spend_limit_usd: Decimal.new("1500")
        })

      assert agent.status == :idle
      assert agent.governance_status == "active"
      test_pid = self()
      {:ok, supervisor} = ExUnit.fetch_test_supervisor()

      mocks = [
        {Issues, [:passthrough],
         [
           checkout_issue: fn candidate, agent, role ->
             assert Cympho.Repo.in_transaction?()
             :meck.passthrough([candidate, agent, role])
           end
         ]},
        {Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Orchestrator, [],
         [
           start_and_run: fn checked_out, _agent_id ->
             refute Cympho.Repo.in_transaction?()
             pid = goal_run_controller!(supervisor)
             send(test_pid, {:dispatched, checked_out.id})
             {:ok, pid}
           end,
           whereis: fn _issue_id -> nil end,
           stop: fn _issue_id, _reason -> :ok end
         ]}
      ]

      with_mocks(mocks) do
        {result, locks} =
          goal_run_capture_locks(fn ->
            Dispatcher.handle_info({:poll_company, company.id}, State.new())
          end)

        assert {:noreply, %State{} = state} = result

        assert locks == [
                 {"companies", "FOR NO KEY UPDATE"},
                 {"goal_runs", "FOR UPDATE"},
                 {"agents", "FOR UPDATE"},
                 {"issues", "FOR UPDATE NOWAIT"},
                 {"goal_runs", :ended_planning_check},
                 {"agents", "FOR UPDATE"},
                 {"issues", "FOR UPDATE"}
               ]

        assert collect_dispatched([]) == [task.id]
        assert MapSet.equal?(state.running_issue_ids, MapSet.new([task.id]))
        assert Cympho.Repo.get!(Cympho.Issues.Issue, task.id).status == :in_progress
        assert Map.get(state.retry_attempts, task.id) == nil
      end
    end

    for holder <- [:engineer, :other_ceo, :nobody], poll <- [:demand_poll, :poll_company] do
      @tag planning_holder: holder, poll: poll
      test "the running planning task held by another agent is skipped quietly: #{holder}, #{poll}",
           %{
             company: company,
             goal: goal,
             agent: agent,
             issue: issue,
             planning_holder: holder,
             poll: poll
           } do
        goal_run_suspend_app_dispatcher!()
        issue |> Ecto.Changeset.change(status: :cancelled) |> Cympho.Repo.update!()

        ceos =
          for n <- 1..2 do
            {:ok, ceo} =
              Agents.create_agent(%{
                name: "Planning CEO #{n}",
                role: :ceo,
                status: :idle,
                company_id: company.id,
                adapter: :claude_code
              })

            ceo
          end

        {:ok, selected} = GoalRuns.ceo(company.id)

        {held_by_id, role} =
          case holder do
            :engineer -> {agent.id, "engineer"}
            :other_ceo -> {Enum.find(ceos, &(&1.id != selected.id)).id, "ceo"}
            :nobody -> {nil, "ceo"}
          end

        task =
          goal_task!(company, goal, %{
            title: "Mission Planning",
            status: :todo,
            priority: "high",
            assignee_id: held_by_id,
            assigned_role: role,
            origin_type: "backlog_planner",
            origin_id: company.id
          })

        _run = goal_run!(company, goal, %{planning_issue_id: task.id})
        {_sibling_agent, sibling} = goal_run_task_for_agent!(company, goal, "sibling")
        test_pid = self()
        {:ok, supervisor} = ExUnit.fetch_test_supervisor()

        mocks = [
          {Runtime, [],
           [
             dispatchable?: fn candidate, _agent ->
               if candidate.id == task.id, do: flunk("must not preflight the wrong holder")
               :ok
             end
           ]},
          {Cympho.RuntimeAdmission, [:passthrough],
           [snapshot: fn _server -> %{goal_run_open_admission() | max_total_runs: 1} end]},
          {Orchestrator, [],
           [
             start_and_run: fn checked_out, _agent_id ->
               if checked_out.id == task.id, do: flunk("must not start the wrong holder")
               send(test_pid, {:dispatched, checked_out.id})
               {:ok, goal_run_controller!(supervisor)}
             end,
             whereis: fn _ -> nil end,
             stop: fn _, _ -> :ok end
           ]}
        ]

        with_mocks(mocks) do
          # One free slot: a global poll loads one row per page; a company poll loads four.
          message = if poll == :demand_poll, do: :demand_poll, else: {:poll_company, company.id}
          assert {:noreply, state} = Dispatcher.handle_info(message, State.new())

          assert collect_dispatched([]) == [sibling.id]
          refute Map.has_key?(state.retry_attempts, task.id)
          refute Cympho.Repo.get_by(Cympho.Wakes.AgentWake, issue_id: task.id)
          fields = [:status, :assignee_id, :assigned_role, :checked_out_at, :checkout_run_id]
          assert Map.take(Cympho.Repo.reload!(task), fields) == Map.take(task, fields)
        end
      end
    end

    test "the checkout transaction reraises a database error that is not a busy lock", %{
      company: company
    } do
      goal_run_suspend_app_dispatcher!()

      mocks = [
        {Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
        {Cympho.RuntimeAdmission, [:passthrough],
         [snapshot: fn _server -> goal_run_open_admission() end]},
        {Issues, [:passthrough],
         [
           checkout_issue: fn _candidate, _agent, _role ->
             raise Postgrex.Error,
               postgres: %{code: "40P01", severity: "ERROR", message: "deadlock detected"}
           end
         ]},
        {Orchestrator, [],
         [
           start_and_run: fn _, _ -> flunk("must not start") end,
           whereis: fn _ -> nil end,
           stop: fn _, _ -> :ok end
         ]}
      ]

      with_mocks(mocks) do
        error =
          assert_raise Postgrex.Error, fn ->
            Dispatcher.handle_info({:poll_company, company.id}, State.new())
          end

        assert error.postgres.code == :deadlock_detected
      end
    end

    test "during a running run an assigned task (including non-goal work) asks for no hire", %{
      company: company,
      goal: goal,
      agent: agent
    } do
      _ceo = goal_run_ceo!(company)
      _run = goal_run!(company, goal)

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Assigned design work without a designer",
          status: :todo,
          company_id: company.id,
          assignee_id: agent.id,
          assigned_role: "designer"
        })

      assert is_nil(issue.goal_id)
      assert issue.assignee_id == agent.id
      refute Enum.any?(Agents.list_agents_by_company(company.id), &(&1.role == :designer))

      Dispatcher.record_dispatch_failure(issue, State.new(), :no_agent)

      assert goal_run_hire_wakes(issue.id) == []

      goal_assigned =
        goal_task!(company, goal, %{assignee_id: agent.id, assigned_role: "designer"})

      Dispatcher.record_dispatch_failure(goal_assigned, State.new(), :no_agent)

      assert goal_run_hire_wakes(goal_assigned.id) == []
    end

    test "during a running run an unassigned task whose role is staffed asks for no hire, even when that agent is paused",
         %{company: company, goal: goal, agent: agent} do
      goal_run_suspend_app_dispatcher!()
      _ceo = goal_run_ceo!(company)
      _run = goal_run!(company, goal)

      {:ok, idle_staffed} =
        Issues.create_issue(%{
          title: "Unowned engineering work while the engineer is idle",
          status: :todo,
          company_id: company.id,
          assigned_role: "engineer"
        })

      Dispatcher.record_dispatch_failure(idle_staffed, State.new(), :no_agent)

      assert goal_run_hire_wakes(idle_staffed.id) == []

      {:ok, _paused} =
        Agents.pause_agent(
          agent,
          "Provider circuit breaker paused this agent after a provider limit."
        )

      {:ok, task} =
        Issues.create_issue(%{
          title: "Unowned engineering work",
          status: :todo,
          company_id: company.id,
          assigned_role: "engineer"
        })

      Dispatcher.record_dispatch_failure(task, State.new(), :no_agent)

      assert goal_run_hire_wakes(task.id) == []
    end

    test "during a running run a temporary worker does not suppress a hire wake", %{
      company: company,
      goal: goal
    } do
      ceo = goal_run_ceo!(company)
      _run = goal_run!(company, goal)

      variants = [
        %{config: %{"temporary" => true}},
        %{runtime_config: %{"temporary" => true}},
        %{runtime_config: %{"one_time" => true}}
      ]

      for {flags, index} <- Enum.with_index(variants, 1) do
        {:ok, temp} =
          Agents.create_agent(
            Map.merge(flags, %{
              name: "Temp designer #{index}",
              role: :designer,
              status: :paused,
              company_id: company.id,
              adapter: :claude_code
            })
          )

        assert Agents.temporary?(temp)
        refute Enum.any?(Agents.list_agents_by_company(company.id), &(&1.id == temp.id))
        refute Enum.any?(Agents.list_for_sidebar(company.id), &(&1.id == temp.id))

        task =
          goal_task!(company, goal, %{
            title: "Unowned design under temp worker #{index}",
            assigned_role: "designer"
          })

        Dispatcher.record_dispatch_failure(task, State.new(), :no_agent)

        assert [wake] = goal_run_hire_wakes(task.id)
        assert wake.agent_id == ceo.id
      end
    end

    test "during a running run an unassigned task whose role has nobody asks for one hire (goal and non-goal work)",
         %{company: company, goal: goal} do
      ceo = goal_run_ceo!(company)
      _run = goal_run!(company, goal)

      goal_unowned =
        goal_task!(company, goal, %{
          title: "Unowned goal design work",
          assigned_role: "designer"
        })

      {:ok, non_goal_unowned} =
        Issues.create_issue(%{
          title: "Unowned non-goal marketing work",
          status: :todo,
          company_id: company.id,
          assigned_role: "marketer"
        })

      Dispatcher.record_dispatch_failure(goal_unowned, State.new(), :no_agent)
      Dispatcher.record_dispatch_failure(non_goal_unowned, State.new(), :no_agent)

      assert [goal_wake] = goal_run_hire_wakes(goal_unowned.id)
      assert goal_wake.agent_id == ceo.id

      assert [non_goal_wake] = goal_run_hire_wakes(non_goal_unowned.id)
      assert non_goal_wake.agent_id == ceo.id
    end

    test "a paused run keeps the legacy hire wake for assigned non-goal work", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      ceo = goal_run_ceo!(company)
      _run = goal_run!(company, goal, %{status: :paused, paused_at: goal_run_now()})
      assert is_nil(issue.goal_id)
      refute is_nil(issue.assignee_id)

      Dispatcher.record_dispatch_failure(issue, State.new(), :no_agent)

      assert [wake] = goal_run_hire_wakes(issue.id)
      assert wake.agent_id == ceo.id
    end

    test "an ended run keeps the legacy hire wake for assigned non-goal work", %{
      company: company,
      goal: goal,
      issue: issue
    } do
      ceo = goal_run_ceo!(company)

      _run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          ended_at: goal_run_now()
        })

      assert is_nil(issue.goal_id)
      refute is_nil(issue.assignee_id)

      Dispatcher.record_dispatch_failure(issue, State.new(), :no_agent)

      assert [wake] = goal_run_hire_wakes(issue.id)
      assert wake.agent_id == ceo.id
    end

    test "during a running run status-only terminated staff do not suppress a hire", %{
      company: company,
      goal: goal
    } do
      ceo = goal_run_ceo!(company)
      _run = goal_run!(company, goal)

      {:ok, designer} =
        Agents.create_agent(%{
          name: "Status-only terminated designer",
          role: :designer,
          status: :terminated,
          governance_status: "active",
          company_id: company.id,
          adapter: :claude_code
        })

      refute Agents.temporary?(designer)
      task = goal_task!(company, goal, %{assigned_role: "designer"})

      Dispatcher.record_dispatch_failure(task, State.new(), :no_agent)

      assert [wake] = goal_run_hire_wakes(task.id)
      assert wake.agent_id == ceo.id
    end

    test "during a running run governance-only terminated staff do not suppress a hire", %{
      company: company,
      goal: goal
    } do
      ceo = goal_run_ceo!(company)
      _run = goal_run!(company, goal)

      {:ok, designer} =
        Agents.create_agent(%{
          name: "Governance-only terminated designer",
          role: :designer,
          status: :idle,
          governance_status: "terminated",
          company_id: company.id,
          adapter: :claude_code
        })

      refute Agents.temporary?(designer)
      task = goal_task!(company, goal, %{assigned_role: "designer"})

      Dispatcher.record_dispatch_failure(task, State.new(), :no_agent)

      assert [wake] = goal_run_hire_wakes(task.id)
      assert wake.agent_id == ceo.id
    end

    test "during a running run a keyword-inferred staffed role asks for no hire", %{
      company: company,
      goal: goal,
      agent: agent
    } do
      goal_run_suspend_app_dispatcher!()
      _ceo = goal_run_ceo!(company)
      _run = goal_run!(company, goal)
      {:ok, _paused} = Agents.pause_agent(agent, "Provider limit paused this agent.")

      task = goal_task!(company, goal, %{title: "Implement the parser", assigned_role: nil})
      assert is_nil(task.assignee_id)
      assert is_nil(task.assigned_role)
      assert Cympho.Orchestrator.Dispatcher.Router.infer_role(task) == :engineer

      Dispatcher.record_dispatch_failure(task, State.new(), :no_agent)

      assert goal_run_hire_wakes(task.id) == []
    end

    test "without a run runtime flags exclude only exact truthy values from shared lists", %{
      company: company,
      agent: permanent
    } do
      assert is_nil(GoalRuns.active_run(company.id))

      {:ok, non_boolean} =
        Agents.create_agent(%{
          name: "Non-boolean runtime flags",
          role: :designer,
          status: :idle,
          company_id: company.id,
          adapter: :claude_code,
          runtime_config: %{"temporary" => "yes", "one_time" => "yes"}
        })

      refute Agents.temporary?(non_boolean)

      temporary_ids =
        for flag <- ["temporary", "one_time"], value <- [true, "true", "1", 1] do
          {:ok, temporary} =
            Agents.create_agent(%{
              name: "Runtime #{flag} #{inspect(value)}",
              role: :designer,
              status: :idle,
              company_id: company.id,
              adapter: :claude_code,
              runtime_config: %{flag => value}
            })

          assert Agents.temporary?(temporary)
          temporary.id
        end

      company_ids = Enum.map(Agents.list_agents_by_company(company.id), & &1.id)
      sidebar_ids = Enum.map(Agents.list_for_sidebar(company.id), & &1.id)

      for ids <- [company_ids, sidebar_ids] do
        assert permanent.id in ids
        assert non_boolean.id in ids
        refute Enum.any?(temporary_ids, &(&1 in ids))
      end
    end

    test "during a running run a status-only terminated CTO falls back to the live CEO", %{
      company: company,
      goal: goal
    } do
      ceo = goal_run_ceo!(company)
      _run = goal_run!(company, goal)

      {:ok, _cto} =
        Agents.create_agent(%{
          name: "Status-only terminated CTO",
          role: :cto,
          status: :terminated,
          governance_status: "active",
          company_id: company.id,
          adapter: :claude_code
        })

      task = goal_task!(company, goal, %{assigned_role: "qa_engineer"})

      Dispatcher.record_dispatch_failure(task, State.new(), :no_agent)

      assert [wake] = goal_run_hire_wakes(task.id)
      assert wake.agent_id == ceo.id
    end

    test "during a running run a status-only terminated older CEO is not the hire owner", %{
      company: company,
      goal: goal
    } do
      old_ceo = goal_run_ceo!(company)

      old_ceo
      |> Ecto.Changeset.change(
        status: :terminated,
        inserted_at: DateTime.add(goal_run_now(), -86_400, :second)
      )
      |> Cympho.Repo.update!()

      ceo = goal_run_ceo!(company)
      _run = goal_run!(company, goal)
      task = goal_task!(company, goal, %{assigned_role: "designer"})

      Dispatcher.record_dispatch_failure(task, State.new(), :no_agent)

      assert [wake] = goal_run_hire_wakes(task.id)
      assert wake.agent_id == ceo.id
    end

    test "with no run an assigned task still asks for a hire, as today", %{
      company: company,
      issue: issue
    } do
      ceo = goal_run_ceo!(company)

      Dispatcher.record_dispatch_failure(issue, State.new(), :no_agent)

      assert [wake] = goal_run_hire_wakes(issue.id)
      assert wake.agent_id == ceo.id
    end

    test "during a running run a delivery role's hire goes to the oldest live CTO, any other role's to the CEO",
         %{company: company, goal: goal} do
      ceo = goal_run_ceo!(company)
      _run = goal_run!(company, goal)

      [_status_pending, _governance_pending, _governance_terminated, oldest_live, _newer] =
        for {name, status, governance_status, days_old} <- [
              {"Status-pending CTO", :pending_approval, "active", 5},
              {"Governance-pending CTO", :idle, "pending_approval", 4},
              {"Governance-terminated CTO", :idle, "terminated", 3},
              {"Oldest live CTO", :idle, "active", 2},
              {"Newer live CTO", :idle, "active", 1}
            ] do
          {:ok, cto} =
            Agents.create_agent(%{
              name: name,
              role: :cto,
              status: status,
              governance_status: governance_status,
              company_id: company.id,
              adapter: :claude_code
            })

          cto
          |> Ecto.Changeset.change(
            inserted_at: DateTime.add(goal_run_now(), -days_old * 86_400, :second)
          )
          |> Cympho.Repo.update!()
        end

      delivery = goal_task!(company, goal, %{assigned_role: "qa_engineer"})
      other = goal_task!(company, goal, %{assigned_role: "designer"})

      Dispatcher.record_dispatch_failure(delivery, State.new(), :no_agent)
      Dispatcher.record_dispatch_failure(other, State.new(), :no_agent)

      assert [delivery_wake] = goal_run_hire_wakes(delivery.id)
      assert delivery_wake.agent_id == oldest_live.id
      assert delivery_wake.metadata["missing_role"] == "qa_engineer"

      assert [other_wake] = goal_run_hire_wakes(other.id)
      assert other_wake.agent_id == ceo.id
    end

    test "during a running run a hire for a task with no role written on it goes by its inferred role",
         %{company: company, goal: goal} do
      goal_run_suspend_app_dispatcher!()
      _ceo = goal_run_ceo!(company)
      _run = goal_run!(company, goal)

      {:ok, cto} =
        Agents.create_agent(%{
          name: "Live CTO",
          role: :cto,
          status: :idle,
          company_id: company.id,
          adapter: :claude_code
        })

      task = goal_task!(company, goal, %{title: "Run the regression suite", assigned_role: nil})
      assert is_nil(task.assignee_id)
      assert is_nil(task.assigned_role)
      assert Cympho.Orchestrator.Dispatcher.Router.infer_role(task) == :qa_engineer

      Dispatcher.record_dispatch_failure(task, State.new(), :no_agent)

      assert [wake] = goal_run_hire_wakes(task.id)
      assert wake.agent_id == cto.id
      assert wake.metadata["missing_role"] == "qa_engineer"

      # The rule is company-wide: work outside the run's goal follows it too.
      non_goal =
        goal_task!(company, goal, %{
          title: "Run the smoke suite",
          assigned_role: nil,
          goal_id: nil
        })

      Dispatcher.record_dispatch_failure(non_goal, State.new(), :no_agent)

      assert [non_goal_wake] = goal_run_hire_wakes(non_goal.id)
      assert non_goal_wake.agent_id == cto.id
    end

    test "with no run a hire for a task with no role written on it still goes to the CEO, as today",
         %{company: company, goal: goal} do
      goal_run_suspend_app_dispatcher!()
      ceo = goal_run_ceo!(company)
      assert is_nil(GoalRuns.active_run(company.id))

      {:ok, _cto} =
        Agents.create_agent(%{
          name: "Live CTO",
          role: :cto,
          status: :idle,
          company_id: company.id,
          adapter: :claude_code
        })

      task = goal_task!(company, goal, %{title: "Run the regression suite", assigned_role: nil})
      assert is_nil(task.assignee_id)
      assert is_nil(task.assigned_role)
      assert Cympho.Orchestrator.Dispatcher.Router.infer_role(task) == :qa_engineer

      Dispatcher.record_dispatch_failure(task, State.new(), :no_agent)

      assert [wake] = goal_run_hire_wakes(task.id)
      assert wake.agent_id == ceo.id
      assert %{"missing_role" => nil} = wake.metadata
    end
  end

  defp collect_dispatched(acc) do
    receive do
      {:dispatched, company_id} -> collect_dispatched([company_id | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp create_registered_survivor(company) do
    unique = System.unique_integer([:positive])

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Restart slot agent #{unique}",
        role: :engineer,
        status: :idle,
        company_id: company.id,
        adapter: :claude_code
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Restart slot issue #{unique}",
        status: :todo,
        company_id: company.id,
        assignee_id: agent.id
      })

    {:ok, checked_out} = Issues.checkout_issue(issue, agent)
    {start_registered_orchestrator(checked_out.id), checked_out}
  end

  defp start_registered_orchestrator(issue_id) do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, issue_id, nil)
        send(parent, {:orchestrator_registered, self(), issue_id})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:orchestrator_registered, ^pid, ^issue_id}, 2_000

    on_exit(fn ->
      if Process.alive?(pid), do: Process.exit(pid, :kill)
    end)

    pid
  end

  defp ensure_dispatcher_for_db_tests do
    case Process.whereis(Dispatcher) do
      nil ->
        {:ok, _} = Dispatcher.start_link([])
        Process.whereis(Dispatcher)

      pid ->
        if Process.alive?(pid) do
          pid
        else
          {:ok, _} = Dispatcher.start_link([])
          Process.whereis(Dispatcher)
        end
    end
  end

  defp goal_run_now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp goal_run_owner!(company) do
    unique = System.unique_integer([:positive])

    {:ok, user} =
      Cympho.Users.create_user(%{
        name: "Run owner #{unique}",
        email: "run-owner-#{unique}@example.com",
        password: "password1234"
      })

    {:ok, _membership} =
      Companies.create_membership(%{company_id: company.id, user_id: user.id, role: "owner"})

    user
  end

  defp goal_run_cap_work!(company, n) do
    {:ok, agent} =
      Agents.create_agent(%{
        name: "Cap agent #{n}",
        role: "engineer",
        status: :idle,
        company_id: company.id,
        adapter: :claude_code
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Cap work #{n}",
        status: :todo,
        company_id: company.id,
        assignee_id: agent.id,
        assigned_role: "engineer"
      })

    issue
  end

  defp goal_run_cap_mocks(test_pid) do
    # Stand-in controllers are children of this test's own supervisor: ExUnit stops
    # them when the test ends, whichever process the mocked start runs in.
    {:ok, supervisor} = ExUnit.fetch_test_supervisor()

    [
      {Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
      {Cympho.RuntimeAdmission, [:passthrough],
       [snapshot: fn _server -> goal_run_open_admission() end]},
      {Orchestrator, [],
       [
         start_and_run: fn checked_out, _agent_id ->
           refute Cympho.Repo.in_transaction?()

           {:ok, pid} =
             Supervisor.start_child(supervisor, %{
               id: make_ref(),
               start: {Task, :start_link, [fn -> Process.sleep(:infinity) end]},
               restart: :temporary
             })

           send(test_pid, {:dispatched, checked_out.id})
           {:ok, pid}
         end,
         whereis: fn _issue_id -> nil end,
         stop: fn _issue_id, _reason -> :ok end
       ]}
    ]
  end

  # The application's own Dispatcher shares the sandbox and sees the global mocks.
  # A test that polls inline and counts dispatches suspends it first, so no other
  # poll can check out its fixtures or write to its mailbox.
  defp goal_run_suspend_app_dispatcher! do
    case Process.whereis(Dispatcher) do
      nil ->
        :ok

      dispatcher ->
        try do
          :ok = :sys.suspend(dispatcher)

          on_exit(fn ->
            # Polls queued meanwhile are handled now, while dispatch is off;
            # the module setup's own on_exit then restores the original settings.
            env = Application.get_env(:cympho, :orchestrator, [])
            Application.put_env(:cympho, :orchestrator, Keyword.put(env, :enabled, false))

            if Process.alive?(dispatcher) do
              :sys.resume(dispatcher)
              _ = GenServer.call(dispatcher, :state)

              # A periodic timer armed earlier in the file must not poll inside a later test.
              :sys.replace_state(dispatcher, fn %State{} = state ->
                if is_reference(state.poll_timer), do: Process.cancel_timer(state.poll_timer)
                %{state | poll_timer: nil, poll_token: nil}
              end)
            end
          end)
        catch
          :exit, _reason ->
            # An older test left it polling as it ended; it died with that test's sandbox.
            wait_until(fn ->
              pid = Process.whereis(Dispatcher)
              assert is_pid(pid) and pid != dispatcher
            end)

            goal_run_suspend_app_dispatcher!()
        end
    end
  end

  # The test config pins admission at 3 total and 3 local runs, which would
  # bind before the company cap. This snapshot leaves room for 10 of each.
  defp goal_run_open_admission do
    %{
      status: :available,
      reason: nil,
      total_running: 0,
      max_total_runs: 10,
      local_running: 0,
      max_local_runs: 10,
      recovery_status: :ok
    }
  end

  defp goal_run_task_for_agent!(company, goal, label, opts \\ []) do
    {:ok, agent} =
      Agents.create_agent(%{
        name: "Goal agent #{label}",
        role: "engineer",
        status: :idle,
        company_id: company.id,
        adapter: :claude_code
      })

    task =
      goal_task!(company, goal, %{
        title: "Goal work #{label}",
        status: :todo,
        assignee_id: agent.id,
        assigned_role: "engineer",
        priority: Keyword.get(opts, :priority, "medium")
      })

    {agent, task}
  end

  # A stand-in controller owned by the test's own supervisor, like the ones in
  # goal_run_cap_mocks/1: ExUnit stops it when the test ends. Take the supervisor
  # in the test body, before the mocks.
  defp goal_run_controller!(supervisor) do
    {:ok, pid} =
      Supervisor.start_child(supervisor, %{
        id: make_ref(),
        start: {Task, :start_link, [fn -> Process.sleep(:infinity) end]},
        restart: :temporary
      })

    pid
  end

  defp goal_run_capture_locks(fun) do
    tag = make_ref()
    parent = self()
    on_exit(fn -> :telemetry.detach(tag) end)

    :ok =
      :telemetry.attach(
        tag,
        [:cympho, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == parent and
               metadata.source in ["companies", "goal_runs", "agents", "issues"] do
            case Regex.run(~r/\bFOR (?:NO KEY )?UPDATE(?: NOWAIT)?\b/, metadata.query) do
              [mode] ->
                send(parent, {:goal_run_lock_query, tag, {metadata.source, mode}})

              nil ->
                if metadata.source == "goal_runs" and
                     String.contains?(metadata.query, ~s("planning_issue_id" =)) do
                  send(
                    parent,
                    {:goal_run_lock_query, tag, {metadata.source, :ended_planning_check}}
                  )
                end
            end
          end
        end,
        nil
      )

    result =
      try do
        fun.()
      after
        :telemetry.detach(tag)
      end

    {result, goal_run_collect_locks(tag, [])}
  end

  defp goal_run_collect_locks(tag, acc) do
    receive do
      {:goal_run_lock_query, ^tag, query} -> goal_run_collect_locks(tag, [query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp goal_run_ceo!(company) do
    {:ok, ceo} =
      Agents.create_agent(%{
        name: "Run CEO",
        role: :ceo,
        status: :idle,
        company_id: company.id,
        adapter: :claude_code
      })

    ceo
  end

  defp goal_run_hire_wakes(issue_id) do
    Cympho.Repo.all(
      from w in Cympho.Wakes.AgentWake,
        where: w.issue_id == ^issue_id and w.reason == "no_agent_for_role"
    )
  end
end
