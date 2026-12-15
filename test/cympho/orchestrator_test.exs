defmodule Cympho.OrchestratorTest do
  use Cympho.DataCase, async: false

  import Mock

  alias Cympho.{
    Adapters.MockAdapter,
    Agents,
    Comments,
    Companies,
    Inbox,
    Issues,
    Orchestrator,
    Repo,
    Wakes,
    WorkProducts
  }

  alias Cympho.Agents.Agent
  alias Cympho.HeartbeatEngine.Run

  @moduletag :capture_log

  setup do
    unless Process.whereis(Cympho.OrchestratorRegistry) do
      start_supervised!({Registry, keys: :unique, name: Cympho.OrchestratorRegistry})
    end

    {:ok, company} =
      Companies.create_company(%{
        name: "Orchestrator Co #{System.unique_integer([:positive])}",
        slug: "orch-co-#{System.unique_integer([:positive])}"
      })

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Orchestrator Agent",
        role: "engineer",
        company_id: company.id,
        adapter: :claude_code,
        adapter_type: "claude_code"
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Orchestrator test issue",
        description: "Test",
        company_id: company.id,
        assigned_role: "engineer"
      })

    case Orchestrator.whereis(issue.id) do
      nil -> :ok
      pid -> GenServer.stop(pid)
    end

    {:ok, company: company, agent: agent, issue: issue, issue_id: issue.id, agent_id: agent.id}
  end

  describe "adapter resolution success path" do
    test "does not dispatch an adapter when another run owns the checkout", %{
      agent: agent,
      issue: issue
    } do
      {:ok, checked_out} = Issues.checkout_issue(issue, agent)

      assert {:ok, owner_run} =
               Cympho.HeartbeatEngine.create_run(%{
                 company_id: checked_out.company_id,
                 agent_id: agent.id,
                 issue_id: checked_out.id,
                 adapter: "claude_code",
                 bind_checkout: true
               })

      assert {:error, {:checkout_run_bind_failed, :checkout_run_conflict}} =
               Orchestrator.start_and_run(checked_out, agent.id)

      reloaded = Issues.get_issue!(checked_out.id)
      assert reloaded.checkout_run_id == owner_run.id

      runs = Cympho.HeartbeatEngine.list_runs_for_issue(checked_out.id)
      assert Enum.count(runs, &(&1.status == "pending")) == 1
      assert Enum.count(runs, &(&1.status == "cancelled")) == 1
    end

    test "company runtime stop cancels the live adapter session", %{
      company: company,
      agent: agent,
      issue: issue
    } do
      session_id = "session-company-stop"
      run_id = Ecto.UUID.generate()
      parent = self()
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, checked_out} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: agent.id,
          checked_out_at: now,
          started_at: now
        })

      trap_exit? = Process.flag(:trap_exit, true)

      try do
        with_mocks([
          {Cympho.Adapters, [],
           [
             resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
           ]},
          {Cympho.HeartbeatEngine, [:passthrough],
           [
             create_run: fn _ -> {:ok, %{id: run_id}} end,
             get_run: fn ^run_id -> {:ok, %{id: run_id}} end,
             start_run: fn _ -> :ok end,
             cancel_run: fn run -> {:ok, Map.put(run, :status, "cancelled")} end
           ]},
          {Cympho.AgentRunner, [],
           [
             run: fn _issue, _agent_id, recipient_pid, opts ->
               _worker =
                 Cympho.AdapterSessions.spawn_registered(session_id, opts, fn ->
                   receive do
                     {:cancel_session, ^session_id, reason} ->
                       send(parent, {:adapter_session_cancelled, reason})
                   end
                 end)

               send(recipient_pid, {:session_started, session_id})
               session_id
             end
           ]}
        ]) do
          assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent.id)
          assert is_pid(pid)
          monitor_ref = Process.monitor(pid)
          assert eventually_adapter_session_registered?(session_id)

          assert {:ok, _updated, runtime_stop} =
                   Companies.stop_company_runtime(company, "operator stop")

          assert runtime_stop.orchestrators_stopped == 1
          assert runtime_stop.adapter_sessions_cancel_requested == 1
          assert runtime_stop.adapter_sessions_cancel_confirmed == 1
          assert runtime_stop.adapter_sessions_still_registered == 0
          assert_receive {:adapter_session_cancelled, {:runtime_stop, "operator stop"}}, 1_000

          assert_receive {:DOWN, ^monitor_ref, :process, ^pid, {:runtime_stop, "operator stop"}},
                         1_000

          refute Process.alive?(pid)
        end
      after
        Process.flag(:trap_exit, trap_exit?)
      end
    end

    test "company runtime stop reports adapter sessions that remain registered", %{
      company: company,
      agent: agent,
      issue: issue
    } do
      session_id = "session-still-registered-stop"
      run_id = Ecto.UUID.generate()
      parent = self()
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, checked_out} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: agent.id,
          checked_out_at: now,
          started_at: now
        })

      trap_exit? = Process.flag(:trap_exit, true)

      try do
        with_mocks([
          {Cympho.Adapters, [],
           [
             resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
           ]},
          {Cympho.HeartbeatEngine, [:passthrough],
           [
             create_run: fn _ -> {:ok, %{id: run_id}} end,
             get_run: fn ^run_id -> {:ok, %{id: run_id}} end,
             start_run: fn _ -> :ok end,
             cancel_run: fn run -> {:ok, Map.put(run, :status, "cancelled")} end
           ]},
          {Cympho.AgentRunner, [],
           [
             run: fn _issue, _agent_id, recipient_pid, opts ->
               worker =
                 Cympho.AdapterSessions.spawn_registered(session_id, opts, fn ->
                   receive do
                     {:cancel_session, ^session_id, reason} ->
                       send(parent, {:adapter_session_cancelled, reason})

                       receive do
                         :shutdown -> :ok
                       end
                   end
                 end)

               send(parent, {:adapter_worker_started, worker})
               send(recipient_pid, {:session_started, session_id})
               session_id
             end
           ]}
        ]) do
          assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent.id)
          monitor_ref = Process.monitor(pid)
          assert_receive {:adapter_worker_started, worker}, 1_000
          assert eventually_adapter_session_registered?(session_id)

          assert {:ok, _updated, runtime_stop} =
                   Companies.stop_company_runtime(company, "operator stop")

          assert runtime_stop.orchestrators_stopped == 1
          assert runtime_stop.adapter_sessions_cancel_requested == 1
          assert runtime_stop.adapter_sessions_cancel_confirmed == 0
          assert runtime_stop.adapter_sessions_still_registered == 1

          assert Enum.any?(
                   runtime_stop.errors,
                   &String.contains?(&1.reason, "adapter_session_still_registered")
                 )

          assert_receive {:adapter_session_cancelled, {:runtime_stop, "operator stop"}}, 1_000

          assert_receive {:DOWN, ^monitor_ref, :process, ^pid, {:runtime_stop, "operator stop"}},
                         1_000

          assert Process.alive?(worker)

          send(worker, :shutdown)
          Cympho.AdapterSessions.unregister(session_id)
        end
      after
        Process.flag(:trap_exit, trap_exit?)
      end
    end

    test "runtime shutdown cancels the active run instead of leaving it running", %{
      agent: agent,
      issue: issue
    } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      {:ok, checked_out} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: agent.id,
          checked_out_at: now,
          started_at: now
        })

      MockAdapter.script(agent.id, checked_out.id, [:silent])
      trap_exit? = Process.flag(:trap_exit, true)

      try do
        with_mocks([
          {Cympho.Adapters, [],
           [
             resolve: fn _ -> {:ok, MockAdapter, %{}} end
           ]}
        ]) do
          assert {:ok, pid} =
                   Orchestrator.start_and_run(checked_out, agent.id,
                     adapter: :mock,
                     adapter_config: %{}
                   )

          monitor_ref = Process.monitor(pid)

          assert {:ok, %Run{status: "running"}} =
                   wait_for_latest_run_status(checked_out.id, "running")

          GenServer.stop(pid, {:runtime_stop, "focused runtime expired"})

          assert_receive {:DOWN, ^monitor_ref, :process, ^pid,
                          {:runtime_stop, "focused runtime expired"}},
                         1_000

          assert {:ok, %Run{status: "cancelled", completed_at: completed_at}} =
                   wait_for_latest_run_status(checked_out.id, "cancelled")

          assert completed_at
          assert Issues.get_issue!(checked_out.id).status == :todo
        end
      after
        Process.flag(:trap_exit, trap_exit?)
      end
    end

    test "owned stop reports deferred cleanup while its adapter child retains admission", %{
      agent: agent,
      issue: issue
    } do
      session_id = "session-owned-stop-stubborn-child"
      run_id = Ecto.UUID.generate()
      parent = self()
      {:ok, checked_out} = Issues.checkout_issue(issue, agent)
      before_count = Cympho.RuntimeAdmission.snapshot().total_running

      with_mocks([
        {Cympho.Adapters, [],
         [resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id -> {:ok, %{id: run_id, status: "running"}} end,
           start_run: fn _ -> :ok end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             worker =
               Cympho.AdapterSessions.spawn_registered(session_id, opts, fn ->
                 receive do
                   {:cancel_session, ^session_id, _reason} ->
                     send(parent, :owned_stop_cancel_requested)
                     receive do: (:shutdown -> :ok)
                 end
               end)

             send(parent, {:owned_stop_worker, worker})
             send(recipient_pid, {:session_started, session_id})
             session_id
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent.id)
        assert_receive {:owned_stop_worker, worker}, 1_000
        assert wait_for_session_id(pid, session_id)
        assert Cympho.RuntimeAdmission.snapshot().total_running == before_count + 1

        assert {:error, :cleanup_pending} =
                 Orchestrator.stop_owned(pid, agent.id, run_id, :operator_stop)

        assert_received :owned_stop_cancel_requested
        assert Process.alive?(worker)
        assert Cympho.RuntimeAdmission.snapshot().total_running == before_count + 1

        send(worker, :shutdown)

        wait_until(fn ->
          assert Cympho.RuntimeAdmission.snapshot().total_running == before_count
        end)
      end
    end

    test "terminal turn keeps runtime admission claim held until delayed worker exits", %{
      agent_id: agent_id,
      agent: agent,
      issue: issue
    } do
      session_id = "session-delayed-worker"
      run_id = Ecto.UUID.generate()
      parent = self()
      {:ok, checked_out} = Issues.checkout_issue(issue, agent)
      before_count = Cympho.RuntimeAdmission.snapshot().total_running

      result = %{
        "content" => [
          %{
            "type" => "text",
            "text" => "Done."
          }
        ]
      }

      with_mocks([
        {Cympho.Adapters, [],
         [resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id -> {:ok, %{id: run_id, status: "running"}} end,
           start_run: fn _ -> :ok end,
           complete_run: fn _run, _attrs -> {:ok, %{id: run_id}} end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             worker =
               Cympho.AdapterSessions.spawn_registered(session_id, opts, fn ->
                 receive do
                   :release_delayed_worker -> :ok
                 end

                 Cympho.AdapterSessions.unregister(session_id)
               end)

             send(parent, {:delayed_worker_pid, worker})
             send(recipient_pid, {:session_started, session_id})
             session_id
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        assert_receive {:delayed_worker_pid, worker}, 1_000
        assert wait_for_session_id(pid, session_id)

        # Claim was acquired on session start
        assert Cympho.RuntimeAdmission.snapshot().total_running == before_count + 1

        # Worker sends terminal turn completed message to orchestrator
        send(pid, {:turn_completed, session_id, result})

        # Process is alive and waiting; Orchestrator is waiting in release_after_adapter_exit
        Process.sleep(50)
        assert Process.alive?(worker)
        assert Process.alive?(pid)

        # Crucial assertion: admission claim remains held while worker is still alive
        assert Cympho.RuntimeAdmission.snapshot().total_running == before_count + 1

        # Now allow the delayed worker to exit
        send(worker, :release_delayed_worker)

        # Claim is released once worker exits, and orchestrator terminates
        wait_until(fn ->
          assert Cympho.RuntimeAdmission.snapshot().total_running == before_count
        end)

        assert :ok = wait_until_stopped(pid)
        refute Cympho.AdapterSessions.registered?(session_id)
      end
    end

    test "owned stop timeout never acknowledges a controller before its DOWN" do
      controller =
        spawn(fn ->
          receive do
            {:"$gen_call", from, {:stop_if_owner, _agent_id, _run_id, _reason}} ->
              GenServer.reply(from, :ok)
              Process.sleep(:infinity)
          end
        end)

      assert {:error, :cleanup_pending} =
               Orchestrator.stop_owned(
                 controller,
                 Ecto.UUID.generate(),
                 Ecto.UUID.generate(),
                 :operator_stop
               )

      refute Process.alive?(controller)
    end

    test "starts session when adapter resolves successfully", %{
      issue_id: issue_id,
      agent_id: agent_id,
      issue: issue
    } do
      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           get_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           start_run: fn _ -> :ok end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(make_ref(), recipient_pid, opts)
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert is_pid(pid)
        assert Process.alive?(pid)

        Orchestrator.stop(issue_id)
      end
    end

    test "does not call the adapter when the initial engine run was cancelled", %{
      agent_id: agent_id,
      issue: issue
    } do
      run_id = Ecto.UUID.generate()
      test_pid = self()

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn _ -> {:ok, MockAdapter, %{}} end]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id ->
             {:ok,
              %{
                id: run_id,
                status: "cancelled",
                adapter: "claude_code",
                agent_id: agent_id,
                issue_id: issue.id
              }}
           end,
           start_run: fn _run -> {:error, {:invalid_status, "cancelled"}} end
         ]},
        {MockAdapter, [:passthrough],
         [
           run: fn _issue, _agent_id, _recipient_pid, _opts ->
             send(test_pid, :adapter_called)
             "unexpected-session"
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert :ok = wait_until_stopped(pid)
        refute_received :adapter_called
      end
    end

    test "does not call the adapter again when a no-output retry run cannot start", %{
      agent_id: agent_id,
      issue: issue
    } do
      initial_run_id = Ecto.UUID.generate()
      retry_run_id = Ecto.UUID.generate()
      session_id = "initial-no-output-session"
      test_pid = self()

      run_ids =
        start_supervised!({Elixir.Agent, fn -> [initial_run_id, retry_run_id] end})

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn _ -> {:ok, MockAdapter, %{}} end]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _attrs ->
             id = Elixir.Agent.get_and_update(run_ids, fn [next | rest] -> {next, rest} end)
             {:ok, %{id: id}}
           end,
           get_run: fn
             ^initial_run_id ->
               {:ok,
                %{
                  id: initial_run_id,
                  status: "running",
                  adapter: "claude_code",
                  agent_id: agent_id,
                  issue_id: issue.id
                }}

             ^retry_run_id ->
               {:ok,
                %{
                  id: retry_run_id,
                  status: "cancelled",
                  adapter: "claude_code",
                  agent_id: agent_id,
                  issue_id: issue.id
                }}
           end,
           start_run: fn
             %{id: ^initial_run_id} = run -> {:ok, run}
             %{id: ^retry_run_id} -> {:error, {:invalid_status, "cancelled"}}
           end,
           fail_run: fn run, _reason, _usage -> {:ok, Map.put(run, :status, "failed")} end
         ]},
        {MockAdapter, [:passthrough],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             worker =
               Cympho.AdapterSessions.spawn_registered(session_id, opts, fn ->
                 send(test_pid, {:adapter_called, self()})

                 receive do
                   {:finish, reason} ->
                     send(recipient_pid, {:turn_ended_with_error, session_id, reason})
                     send(test_pid, {:terminal_sent, self()})

                     receive do
                       :finish_worker -> :ok
                     end
                 end

                 Cympho.AdapterSessions.unregister(session_id)
               end)

             send(test_pid, {:adapter_worker, worker})
             session_id
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert_receive {:adapter_called, worker}, 1_000
        assert_receive {:adapter_worker, ^worker}, 1_000
        assert wait_for_session_id(pid, session_id)

        monitor_ref = Process.monitor(pid)
        send(worker, {:finish, :no_output})
        assert_receive {:terminal_sent, ^worker}, 1_000
        send(worker, :finish_worker)
        assert_receive {:DOWN, ^monitor_ref, :process, ^pid, :normal}, 5_000

        refute_receive :adapter_called, 100

        assert Elixir.Agent.get(run_ids, & &1) == []
      end
    end

    test "does not call the adapter again when a provider fallback run cannot start", %{
      agent: agent,
      agent_id: agent_id,
      issue: issue
    } do
      {:ok, _agent} =
        Agents.update_agent(agent, %{
          runtime_config: %{
            "profile_id" => "codex-gpt-5.5",
            "fallback_profile_ids" => ["codex-mini"]
          }
        })

      initial_run_id = Ecto.UUID.generate()
      fallback_run_id = Ecto.UUID.generate()
      session_id = "initial-provider-outage-session"
      test_pid = self()

      run_ids =
        start_supervised!({Elixir.Agent, fn -> [initial_run_id, fallback_run_id] end})

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn _ -> {:ok, MockAdapter, %{}} end]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _attrs ->
             id = Elixir.Agent.get_and_update(run_ids, fn [next | rest] -> {next, rest} end)
             {:ok, %{id: id}}
           end,
           get_run: fn
             ^initial_run_id ->
               {:ok,
                %{
                  id: initial_run_id,
                  status: "running",
                  adapter: "claude_code",
                  agent_id: agent_id,
                  issue_id: issue.id
                }}

             ^fallback_run_id ->
               {:ok,
                %{
                  id: fallback_run_id,
                  status: "recovered",
                  adapter: "codex",
                  agent_id: agent_id,
                  issue_id: issue.id
                }}
           end,
           start_run: fn
             %{id: ^initial_run_id} = run -> {:ok, run}
             %{id: ^fallback_run_id} -> {:error, {:invalid_status, "recovered"}}
           end,
           fail_run: fn run, _reason, _usage -> {:ok, Map.put(run, :status, "failed")} end
         ]},
        {MockAdapter, [:passthrough],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             worker =
               Cympho.AdapterSessions.spawn_registered(session_id, opts, fn ->
                 send(test_pid, {:adapter_called, self()})

                 receive do
                   {:finish, reason} ->
                     send(recipient_pid, {:turn_ended_with_error, session_id, reason})
                     send(test_pid, {:terminal_sent, self()})

                     receive do
                       :finish_worker -> :ok
                     end
                 end

                 Cympho.AdapterSessions.unregister(session_id)
               end)

             send(test_pid, {:adapter_worker, worker})
             session_id
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert_receive {:adapter_called, worker}, 1_000
        assert_receive {:adapter_worker, ^worker}, 1_000
        assert wait_for_session_id(pid, session_id)

        monitor_ref = Process.monitor(pid)
        send(worker, {:finish, {:http_error, 503, "unavailable"}})
        assert_receive {:terminal_sent, ^worker}, 1_000
        send(worker, :finish_worker)
        assert_receive {:DOWN, ^monitor_ref, :process, ^pid, :normal}, 5_000

        refute_receive :adapter_called, 100
        assert Elixir.Agent.get(run_ids, & &1) == []
      end
    end

    test "creates heartbeat run on success", %{
      issue_id: issue_id,
      agent_id: agent_id,
      issue: issue
    } do
      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           get_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           start_run: fn _ -> :ok end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(make_ref(), recipient_pid, opts)
           end
         ]}
      ]) do
        {:ok, _pid} = Orchestrator.start_and_run(issue, agent_id)

        assert_called(Cympho.HeartbeatEngine.create_run(:_))

        Orchestrator.stop(issue_id)
      end
    end

    test "parses cympho-actions from the claude CLI json envelope (result field)", %{
      agent_id: agent_id,
      issue: issue
    } do
      session_id = "session-cli-envelope"
      run_id = Ecto.UUID.generate()
      test_pid = self()

      # `claude -p --output-format json` returns the agent's text under
      # "result" (not a Messages-API "content" list), token usage under
      # snake_case "usage" (with cache_* fields), and cost under
      # "total_cost_usd" / camelCase modelUsage.costUSD.
      result = %{
        "type" => "result",
        "is_error" => false,
        "num_turns" => 3,
        "total_cost_usd" => 2.25,
        "usage" => %{
          "input_tokens" => 19,
          "cache_creation_input_tokens" => 193_082,
          "cache_read_input_tokens" => 14_350,
          "output_tokens" => 8_655
        },
        "modelUsage" => %{
          "claude-opus-4-8" => %{
            "inputTokens" => 19,
            "outputTokens" => 8_655,
            "costUSD" => 2.25
          }
        },
        "result" => """
        Delivered.

        ```cympho-actions
        {"actions":[{"type":"attach_work_product","title":"CLI envelope artifact","kind":"document","description":"From result-field envelope"}]}
        ```
        """
      }

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id -> {:ok, %{id: run_id}} end,
           start_run: fn _ -> :ok end,
           complete_run: fn _run, attrs ->
             send(test_pid, {:run_completed_attrs, attrs})
             {:ok, %{id: run_id}}
           end,
           fail_run: fn _run, _reason, _usage -> {:ok, %{id: run_id}} end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(session_id, recipient_pid, opts)
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert wait_for_session_id(pid, session_id)
        send(pid, {:turn_completed, session_id, result})
        assert :ok = finish_synthetic_worker(session_id)
        assert :ok = wait_until_stopped(pid)

        [work_product] = WorkProducts.list_work_products(issue.id)
        assert work_product.title == "CLI envelope artifact"

        # Real spend must reach the run record — $0 here means budgets are blind.
        assert_receive {:run_completed_attrs, attrs}
        assert Decimal.eq?(attrs.cost_usd, Decimal.from_float(2.25))
        assert attrs.input_tokens == 19 + 193_082 + 14_350
        assert attrs.output_tokens == 8_655
      end
    end

    test "falls back to modelUsage cost when the envelope total is missing", %{
      agent_id: agent_id,
      issue: issue
    } do
      session_id = "session-modelusage-cost"
      run_id = Ecto.UUID.generate()
      test_pid = self()

      result = %{
        "type" => "result",
        "is_error" => false,
        "modelUsage" => %{
          "claude-opus-4-8" => %{
            "inputTokens" => 100,
            "cacheReadInputTokens" => 2_000,
            "outputTokens" => 500,
            "costUSD" => 0.42
          },
          "claude-haiku-4-5" => %{
            "inputTokens" => 50,
            "outputTokens" => 20,
            "costUSD" => 0.01
          }
        },
        "result" => """
        Done.

        ```cympho-actions
        {"actions":[{"type":"comment","body":"Noted."}]}
        ```
        """
      }

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id -> {:ok, %{id: run_id}} end,
           start_run: fn _ -> :ok end,
           complete_run: fn _run, attrs ->
             send(test_pid, {:run_completed_attrs, attrs})
             {:ok, %{id: run_id}}
           end,
           fail_run: fn _run, _reason, _usage -> {:ok, %{id: run_id}} end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(session_id, recipient_pid, opts)
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert wait_for_session_id(pid, session_id)
        send(pid, {:turn_completed, session_id, result})
        assert :ok = finish_synthetic_worker(session_id)
        assert :ok = wait_until_stopped(pid)

        assert_receive {:run_completed_attrs, attrs}
        assert Decimal.eq?(attrs.cost_usd, Decimal.from_float(0.43))
        assert attrs.input_tokens == 100 + 2_000 + 50
        assert attrs.output_tokens == 520
      end
    end

    test "accounts for OpenAI-compatible usage preserved by the chat adapter", %{
      agent_id: agent_id,
      issue: issue
    } do
      session_id = "session-openai-chat-usage"
      run_id = Ecto.UUID.generate()
      test_pid = self()

      body =
        Jason.encode!(%{
          "choices" => [
            %{
              "message" => %{
                "content" => """
                Delivered through LLMotions.

                ```cympho-actions
                {"actions":[{"type":"attach_work_product","title":"LLMotions artifact","kind":"document","description":"Usage propagation evidence"}]}
                ```
                """
              }
            }
          ],
          "usage" => %{
            "prompt_tokens" => 1_200,
            "completion_tokens" => 300,
            "total_tokens" => 1_500
          },
          "cost_usd" => "1.25"
        })

      assert {:ok, result} = Cympho.Adapters.OpenAIChatAdapter.parse_chat_response(body)

      with_mocks([
        {Cympho.Adapters, [],
         [resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id -> {:ok, %{id: run_id}} end,
           start_run: fn _ -> :ok end,
           complete_run: fn _run, attrs ->
             send(test_pid, {:run_completed_attrs, attrs})
             {:ok, %{id: run_id}}
           end,
           fail_run: fn _run, _reason, _usage -> {:ok, %{id: run_id}} end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(session_id, recipient_pid, opts)
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert wait_for_session_id(pid, session_id)
        send(pid, {:turn_completed, session_id, result})
        assert :ok = finish_synthetic_worker(session_id)
        assert :ok = wait_until_stopped(pid)

        assert_receive {:run_completed_attrs, attrs}
        assert attrs.input_tokens == 1_200
        assert attrs.output_tokens == 300
        assert Decimal.eq?(attrs.cost_usd, Decimal.new("1.25"))
      end
    end

    test "adds a generated delivery comment when artifact action omits owner note", %{
      agent_id: agent_id,
      issue: issue
    } do
      session_id = "session-auto-note"
      run_id = Ecto.UUID.generate()

      result = %{
        "content" => [
          %{
            "type" => "text",
            "text" => """
            Done.

            ```cympho-actions
            {"actions":[{"type":"attach_work_product","title":"Artifact bundle","kind":"document","description":"Output bundle"}]}
            ```
            """
          }
        ]
      }

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id -> {:ok, %{id: run_id}} end,
           start_run: fn _ -> :ok end,
           fail_run: fn _run, _reason, _usage -> {:ok, %{id: run_id}} end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(session_id, recipient_pid, opts)
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert wait_for_session_id(pid, session_id)
        send(pid, {:turn_completed, session_id, result})
        assert :ok = finish_synthetic_worker(session_id)
        assert :ok = wait_until_stopped(pid)

        comments = Comments.list_comments(issue.id)

        assert Enum.any?(
                 comments,
                 &(&1.body =~ "[delivery] What happened: attached review evidence")
               )

        assert Enum.any?(comments, &(&1.body =~ "Artifact bundle"))

        [work_product] = WorkProducts.list_work_products(issue.id)
        assert work_product.title == "Artifact bundle"
      end
    end

    test "queues a completion contract nudge when a successful run leaves missing evidence", %{
      agent_id: agent_id,
      issue: issue
    } do
      session_id = "session-contract-nudge"
      run_id = Ecto.UUID.generate()
      issue_id = issue.id
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      result = %{
        "content" => [
          %{
            "type" => "text",
            "text" => """
            Done.

            ```cympho-actions
            {"actions":[{"type":"comment","body":"Done."}]}
            ```
            """
          }
        ]
      }

      completed_run = %Run{
        id: run_id,
        issue_id: issue.id,
        agent_id: agent_id,
        status: "completed",
        adapter: "claude_code",
        inserted_at: now,
        completed_at: now
      }

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id -> {:ok, %{id: run_id}} end,
           start_run: fn _ -> :ok end,
           complete_run: fn _run, _attrs -> {:ok, %{id: run_id}} end,
           list_runs_for_issue: fn ^issue_id -> [completed_run] end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(session_id, recipient_pid, opts)
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert wait_for_session_id(pid, session_id)
        send(pid, {:turn_completed, session_id, result})
        assert :ok = finish_synthetic_worker(session_id)

        assert [wake] = wait_for_review_nudges(issue.id)
        assert wake.agent_id == agent_id
        assert wake.metadata["source"] == "review_nudge"
        assert "Work product" in wake.metadata["blocker_labels"]
        assert "Delivery comment" in wake.metadata["blocker_labels"]
        assert Inbox.get_inbox_state(issue.id, agent_id)

        assert Enum.any?(Comments.list_comments(issue.id), fn comment ->
                 comment.author_type == "system" and
                   comment.body =~ "Auto-nudge queued for Orchestrator Agent"
               end)

        assert :ok = wait_until_stopped(pid)
      end
    end

    test "retries provider limit failures with the next runtime profile", %{
      agent: agent,
      agent_id: agent_id,
      issue: issue
    } do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      {:ok, _agent} =
        Agents.update_agent(agent, %{
          runtime_config: %{
            "profile_id" => "codex-gpt-5.5",
            "fallback_profile_ids" => ["codex-mini"]
          }
        })

      fallback_result = %{
        "content" => [
          %{
            "type" => "text",
            "text" => """
            Fallback completed.

            ```cympho-actions
            {"actions":[{"type":"comment","body":"Fallback profile completed the turn."}]}
            ```
            """
          }
        ]
      }

      {:ok, raw_issue} =
        Issues.create_issue(%{
          company_id: issue.company_id,
          title: "Raw provider result",
          assigned_role: issue.assigned_role
        })

      for {issue, reason} <- [
            {issue, {:provider_failure, :rate_limited, "HTTP 429 Too Many Requests"}},
            {raw_issue, {:result_error, "rate limit exceeded"}}
          ] do
        :ok = MockAdapter.script(agent_id, issue.id, [:silent])
        {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

        with_mocks([
          {Cympho.Adapters, [],
           [
             resolve: fn %{adapter: adapter, config: config} ->
               send(test_pid, {:resolved_runtime, adapter, config})
               {:ok, MockAdapter, config}
             end
           ]}
        ]) do
          goal_run_start_and_wait!(checked_out, agent_id, fn pid ->
            assert_receive {:resolved_runtime, :claude_code, _primary_config}, 2_000

            primary_session_id =
              wait_until(fn ->
                id = :sys.get_state(pid).session_id
                assert not is_nil(id)
                id
              end)

            send(pid, {:turn_ended_with_error, primary_session_id, reason})
            assert :ok = finish_synthetic_worker(primary_session_id)
            assert_receive {:resolved_runtime, :codex, fallback_config}, 2_000
            assert fallback_config["model"] == "gpt-5.4-mini"

            fallback_session_id =
              wait_until(fn ->
                id = :sys.get_state(pid).session_id
                assert not is_nil(id) and id != primary_session_id
                id
              end)

            send(pid, {:turn_completed, fallback_session_id, fallback_result})
            assert :ok = finish_synthetic_worker(fallback_session_id)
          end)

          comments = Comments.list_comments(issue.id)

          assert Enum.any?(comments, &(&1.body =~ "retrying with runtime profile Codex mini"))
          assert Enum.any?(comments, &(&1.body =~ "Fallback completed."))

          refute Enum.any?(comments, &(&1.body =~ "Provider rate limited"))
        end
      end
    end

    test "retries transient provider outages with the next runtime profile without pausing", %{
      agent: agent,
      agent_id: agent_id,
      issue: issue
    } do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      {:ok, _agent} =
        Agents.update_agent(agent, %{
          runtime_config: %{
            "profile_id" => "codex-gpt-5.5",
            "fallback_profile_ids" => ["codex-mini"]
          }
        })

      fallback_result = %{
        "content" => [
          %{
            "type" => "text",
            "text" => """
            Fallback completed after provider outage.

            ```cympho-actions
            {"actions":[{"type":"comment","body":"Fallback profile recovered from provider outage."}]}
            ```
            """
          }
        ]
      }

      MockAdapter.script(agent_id, issue.id, [
        %{error: {:http_error, 503, "service unavailable"}},
        %{result: fallback_result}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{adapter: adapter, config: config} ->
             send(test_pid, {:resolved_runtime, adapter, config})
             {:ok, MockAdapter, config}
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        wait_until_stopped(pid)

        assert_received {:resolved_runtime, :claude_code, _primary_config}
        assert_received {:resolved_runtime, :codex, fallback_config}
        assert fallback_config["model"] == "gpt-5.4-mini"

        comments = Comments.list_comments(issue.id)

        assert Enum.any?(comments, &(&1.body =~ "Provider temporarily unavailable"))
        assert Enum.any?(comments, &(&1.body =~ "retrying with runtime profile Codex mini"))
        assert Enum.any?(comments, &(&1.body =~ "Fallback completed after provider outage."))

        reloaded_agent = Repo.get!(Agent, agent_id)
        refute reloaded_agent.status == :paused
        refute (reloaded_agent.pause_reason || "") =~ "Provider circuit breaker"
      end
    end

    test "blocks visibly when provider fallback profiles are exhausted", %{
      agent: agent,
      agent_id: agent_id,
      issue: issue
    } do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      {:ok, _agent} =
        Agents.update_agent(agent, %{
          runtime_config: %{
            "profile_id" => "codex-gpt-5.5",
            "fallback_profile_ids" => ["codex-mini"]
          }
        })

      MockAdapter.script(agent_id, issue.id, [
        %{error: {:provider_failure, :quota_exceeded, "insufficient_quota"}}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      {:ok, queued_issue} =
        Issues.create_issue(%{
          title: "Queued provider work",
          description: "Should not keep waking after provider breaker trips.",
          company_id: issue.company_id,
          status: :todo,
          assignee_id: agent_id,
          assigned_role: "engineer"
        })

      {:ok, queued_wake} =
        Wakes.do_wake_agent(agent_id, queued_issue.id, "manual_dispatch", "system", nil, %{
          "source" => "test"
        })

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn
             %{adapter: :claude_code, config: config} ->
               send(test_pid, {:resolved_runtime, :claude_code, config})
               {:ok, MockAdapter, config}

             %{adapter: :codex} ->
               send(test_pid, {:resolved_runtime, :codex, %{}})
               {:error, :no_adapter_available}
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        wait_until_stopped(pid)

        assert_received {:resolved_runtime, :claude_code, _primary_config}
        assert_received {:resolved_runtime, :codex, _fallback_config}

        comments = Comments.list_comments(issue.id)

        assert Enum.any?(comments, &(&1.body =~ "Provider quota exceeded"))
        refute Enum.any?(comments, &(&1.body =~ "retrying with runtime profile"))
        assert Issues.get_issue!(issue.id).status == :blocked

        reloaded_agent = Repo.get!(Agent, agent_id)
        assert reloaded_agent.status == :paused
        assert reloaded_agent.governance_status == "paused"
        assert reloaded_agent.pause_reason =~ "Provider circuit breaker paused this agent"

        assert reloaded_agent.pause_reason =~
                 "Fix credentials, quota, or a backup runtime, then resume the agent."

        reloaded_wake = Wakes.get_agent_wake!(queued_wake.id)
        assert reloaded_wake.status == "cancelled"
        assert reloaded_wake.last_error =~ "Provider circuit breaker paused this agent"
        assert is_nil(Issues.get_issue!(queued_issue.id).assignee_id)

        comments = Comments.list_comments(issue.id)
        assert Enum.any?(comments, &(&1.body =~ "cancelled 1 queued wake"))
      end
    end

    for {label, reason} <- [
          {"a provider limit", {:provider_failure, :rate_limited, "HTTP 429 Too Many Requests"}},
          {"a provider outage", {:http_error, 503, "service unavailable"}}
        ] do
      test "retries #{label} once on the typed backup runtime, not a legacy list", %{
        agent: agent,
        agent_id: agent_id,
        issue: issue
      } do
        test_pid = self()
        MockAdapter.clear()
        on_exit(fn -> MockAdapter.clear() end)

        {:ok, _agent} =
          Agents.update_agent(agent, %{
            config: %{
              "command" => "cz",
              "endpoint" => "https://main-gateway.example.com/v1",
              "api_key" => "sentinel-main-key"
            },
            runtime_config: %{
              "profile_id" => "codex-gpt-5.5",
              "fallback_profile_ids" => ["codex-mini"],
              "backup" => %{
                "adapter" => "codex",
                "model" => "o4-mini",
                "endpoint" => "https://backup-gateway.example.com/v1"
              }
            }
          })

        MockAdapter.script(agent_id, issue.id, [
          %{error: unquote(Macro.escape(reason))},
          %{result: %{"content" => [%{"type" => "text", "text" => "Backup completed."}]}}
        ])

        {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

        with_mocks([
          {Cympho.Adapters, [],
           [
             resolve: fn %{adapter: adapter, config: config} ->
               send(test_pid, {:resolved_runtime, adapter, config})
               {:ok, MockAdapter, config}
             end
           ]}
        ]) do
          assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
          wait_until_stopped(pid)

          assert_received {:resolved_runtime, :claude_code, _primary_config}
          assert_received {:resolved_runtime, :codex, backup_config}
          refute_received {:resolved_runtime, _adapter, _config}

          # Only the backup's routing keys route it; the main key stays behind.
          assert backup_config["model"] == "o4-mini"
          assert backup_config["base_url"] == "https://backup-gateway.example.com/v1"
          assert backup_config["endpoint"] == nil
          assert backup_config["command"] == nil
          assert backup_config["provider"] == nil
          refute Map.has_key?(backup_config, "api_key")

          comments = Comments.list_comments(issue.id)

          assert Enum.any?(
                   comments,
                   &(&1.body =~ "retrying with the backup runtime (Codex · o4-mini).")
                 )

          refute Enum.any?(comments, &(&1.body =~ "retrying with runtime profile"))
          assert Enum.any?(comments, &(&1.body =~ "Backup completed."))

          runs = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
          assert length(runs) == 2
          assert [%Run{}] = Enum.filter(runs, &(&1.adapter == "codex"))
        end
      end
    end

    test "starts no backup run for a failure that is not a provider limit or outage", %{
      agent: agent,
      agent_id: agent_id,
      issue: issue
    } do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      {:ok, _agent} =
        Agents.update_agent(agent, %{
          runtime_config: %{"backup" => %{"adapter" => "codex", "model" => "o4-mini"}}
        })

      MockAdapter.script(agent_id, issue.id, [%{error: {:http_error, 400, "bad request"}}])
      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{adapter: adapter, config: config} ->
             send(test_pid, {:resolved_runtime, adapter, config})
             {:ok, MockAdapter, config}
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        wait_until_stopped(pid)

        assert_received {:resolved_runtime, :claude_code, _primary_config}
        refute_received {:resolved_runtime, _adapter, _config}
        refute Enum.any?(Comments.list_comments(issue.id), &(&1.body =~ "backup runtime"))
        assert [_primary] = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
      end
    end

    test "starts no fallback run without a backup or an explicit list, whatever the profile", %{
      agent: agent,
      agent_id: agent_id,
      issue: issue
    } do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      # codex-gpt-5.5 used to carry a default chain (codex-mini, process-codex).
      {:ok, _agent} =
        Agents.update_agent(agent, %{runtime_config: %{"profile_id" => "codex-gpt-5.5"}})

      MockAdapter.script(agent_id, issue.id, [
        %{error: {:provider_failure, :quota_exceeded, "insufficient_quota"}}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{adapter: adapter, config: config} ->
             send(test_pid, {:resolved_runtime, adapter, config})
             {:ok, MockAdapter, config}
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        wait_until_stopped(pid)

        assert_received {:resolved_runtime, :claude_code, _primary_config}
        refute_received {:resolved_runtime, _adapter, _config}
        refute Enum.any?(Comments.list_comments(issue.id), &(&1.body =~ "retrying with"))
        assert [_primary] = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
      end
    end

    test "records a refused backup and tries no other runtime", %{
      agent: agent,
      agent_id: agent_id,
      issue: issue
    } do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      # The backup's host is not approved for company keys and it has no key
      # of its own; the main agent's stored key must not stand in for one.
      {:ok, _agent} =
        Agents.update_agent(agent, %{
          config: %{"api_key" => "sentinel-main-key"},
          runtime_config: %{
            "fallback_profile_ids" => ["codex-mini"],
            "backup" => %{
              "adapter" => "openai_chat",
              "endpoint" => "https://unapproved-gateway.example.net/v1",
              "model" => "qwen3.6-flash"
            }
          }
        })

      MockAdapter.script(agent_id, issue.id, [
        %{error: {:http_error, 429, "Too Many Requests"}}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{adapter: adapter, config: config} ->
             send(test_pid, {:resolved_runtime, adapter, config})
             {:ok, MockAdapter, config}
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        wait_until_stopped(pid)

        assert_received {:resolved_runtime, :claude_code, _primary_config}
        refute_received {:resolved_runtime, _adapter, _config}
        refute Enum.any?(Comments.list_comments(issue.id), &(&1.body =~ "retrying with"))

        runs = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
        assert length(runs) == 2

        assert [%Run{status: "failed"} = refused] =
                 Enum.filter(runs, &(&1.adapter == "openai_chat"))

        assert refused.run_metadata["adapter_error"]["raw"] ==
                 ~s({:fallback_preflight_failed, "backup", :missing_api_key})
      end
    end

    test "a no-work retry of a backup run stays on the backup", %{
      agent: agent,
      agent_id: agent_id,
      issue: issue
    } do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      {:ok, _agent} =
        Agents.update_agent(agent, %{
          runtime_config: %{"backup" => %{"adapter" => "codex", "model" => "o4-mini"}}
        })

      MockAdapter.script(agent_id, issue.id, [
        %{error: {:http_error, 503, "service unavailable"}},
        %{error: :no_output},
        %{result: %{"content" => [%{"type" => "text", "text" => "Retry completed."}]}}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{adapter: adapter, config: config} ->
             send(test_pid, {:resolved_runtime, adapter, config})
             {:ok, MockAdapter, config}
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        wait_until_stopped(pid)

        assert_received {:resolved_runtime, :claude_code, _primary_config}
        assert_received {:resolved_runtime, :codex, %{"model" => "o4-mini"}}
        assert_received {:resolved_runtime, :codex, %{"model" => "o4-mini"}}
        refute_received {:resolved_runtime, _adapter, _config}

        comments = Comments.list_comments(issue.id)
        assert Enum.any?(comments, &(&1.body =~ "retrying with the backup runtime"))
        assert Enum.any?(comments, &(&1.body =~ "retrying once with the same runtime"))
        assert Enum.any?(comments, &(&1.body =~ "Retry completed."))

        runs = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
        assert Enum.count(runs, &(&1.adapter == "codex")) == 2
      end
    end

    test "redacts runtime secret values from adapter failure diagnostics", %{
      agent: agent,
      agent_id: agent_id,
      issue: issue
    } do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)
      secret = "runtime-secret-sentinel-0123456789"

      {:ok, _agent} =
        Agents.update_agent(agent, %{runtime_config: %{"env" => %{"OPENCLAW_API_KEY" => secret}}})

      MockAdapter.script(agent_id, issue.id, [
        %{error: {:http_error, 401, "upstream echoed credential #{secret}"}}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_mocks([
            {Cympho.Adapters, [],
             [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
          ]) do
            assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
            wait_until_stopped(pid)
          end
        end)

      assert {:ok, run} = wait_for_latest_run_status(issue.id, "failed")
      assert run.log_excerpt =~ "[REDACTED]"
      refute run.log_excerpt =~ secret
      refute inspect(run.run_metadata["adapter_error"]) =~ secret
      refute log =~ secret
      refute Enum.any?(Comments.list_comments(issue.id), &(&1.body =~ secret))
    end

    test "redacts Secrets-store values of any name or length, including inside error structs",
         %{company: company, agent_id: agent_id, issue: issue} do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)
      deploy = "plain-deploy-sentinel-value"
      short = "QzX7"
      put_company_secret(company, "DEPLOY_VALUE", deploy)
      put_company_secret(company, "OPENCLAW_API_KEY", short)

      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
      on_exit(fn -> :gen_tcp.close(listen) end)
      {:ok, port} = :inet.port(listen)

      {:error, %Finch.HTTPError{} = http_error} =
        Finch.build(:get, "http://127.0.0.1:#{port}/", [{"x-deploy", "#{deploy} #{short}\n"}])
        |> Finch.request(Cympho.Finch)

      MockAdapter.script(agent_id, issue.id, [%{error: {:request_failed, http_error}}])
      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_mocks([
            {Cympho.Adapters, [],
             [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
          ]) do
            assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
            wait_until_stopped(pid)
          end
        end)

      assert {:ok, run} = wait_for_latest_run_status(issue.id, "failed")
      stored = "#{run.log_excerpt} #{inspect(run.run_metadata)}"
      comments = Comments.list_comments(issue.id)
      assert log =~ "[REDACTED]"

      for value <- [deploy, short] do
        refute log =~ value
        refute stored =~ value
        refute Enum.any?(comments, &(&1.body =~ value))
      end
    end

    test "redacts short runtime-config credentials and short Secrets-store values inside words",
         %{agent: agent, company: company, agent_id: agent_id, issue: issue} do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)
      put_company_secret(company, "DEPLOY_PIN", "QzX7")

      {:ok, _agent} =
        Agents.update_agent(agent, %{
          runtime_config: %{"env" => %{"OPENCLAW_API_KEY" => "Rk9w", "DISABLE_AUTH" => "1"}}
        })

      MockAdapter.script(agent_id, issue.id, [
        %{error: {:http_error, 401, "status 401: credential Rk9w rejected, pin abcQzX7def"}}
      ])

      {stored, log, comments} = run_failing_mock_session(issue, agent_id)

      # DISABLE_AUTH is a flag, not a credential, so its "1" is left alone.
      assert stored =~ "status 401"

      for value <- ["Rk9w", "QzX7"] do
        refute log =~ value
        refute stored =~ value
        refute Enum.any?(comments, &(&1.body =~ value))
      end
    end

    test "redacts a Secrets-store value used as a key of a structured Agrenting failure",
         %{company: company, agent_id: agent_id, issue: issue} do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)
      secret = "plain-key-sentinel-value"
      put_company_secret(company, "DEPLOY_VALUE", secret)

      # AgrentingAdapter forwards a failed hiring's structured failed_reason.
      MockAdapter.script(agent_id, issue.id, [
        %{error: {:agrenting_hiring_terminal, "failed", %{secret => "rejected"}}}
      ])

      {stored, log, comments} = run_failing_mock_session(issue, agent_id)
      assert log =~ "[REDACTED]"

      refute log =~ secret
      refute stored =~ secret
      refute Enum.any?(comments, &(&1.body =~ secret))
    end

    test "redacts the host and application credentials adapters fall back to", %{
      agent_id: agent_id,
      issue: issue
    } do
      MockAdapter.clear()
      original_app = Application.get_env(:cympho, :openclaw_api_key)
      original_host = System.get_env("CURSOR_API_KEY")
      Application.put_env(:cympho, :openclaw_api_key, "app-fallback-sentinel-0123")
      System.put_env("CURSOR_API_KEY", "host-cursor-sentinel-0123")

      on_exit(fn ->
        MockAdapter.clear()

        if original_app,
          do: Application.put_env(:cympho, :openclaw_api_key, original_app),
          else: Application.delete_env(:cympho, :openclaw_api_key)

        if original_host,
          do: System.put_env("CURSOR_API_KEY", original_host),
          else: System.delete_env("CURSOR_API_KEY")
      end)

      MockAdapter.script(agent_id, issue.id, [
        %{error: {:http_error, 401, "app-fallback-sentinel-0123 / host-cursor-sentinel-0123"}}
      ])

      {stored, log, comments} = run_failing_mock_session(issue, agent_id)
      assert stored =~ "[REDACTED]"

      for value <- ["app-fallback-sentinel", "host-cursor-sentinel"] do
        refute log =~ value
        refute stored =~ value
        refute Enum.any?(comments, &(&1.body =~ value))
      end
    end

    test "redacts Secrets-store values from no-work retry comments", %{
      company: company,
      agent_id: agent_id,
      issue: issue
    } do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)
      secret = "plain-parse-sentinel-value"
      put_company_secret(company, "DEPLOY_VALUE", secret)

      MockAdapter.script(agent_id, issue.id, [
        %{error: {:parse_error, "garbage #{secret}"}},
        %{error: {:parse_error, "garbage #{secret}"}}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        assert :ok = wait_until_stopped(pid)
      end

      comments = Comments.list_comments(issue.id)
      assert Enum.any?(comments, &(&1.body =~ "retrying once with the same runtime"))
      assert Enum.any?(comments, &(&1.body =~ "released for redispatch"))
      assert Enum.any?(comments, &(&1.body =~ "[REDACTED]"))
      refute Enum.any?(comments, &(&1.body =~ secret))
    end

    test "redacts Secrets-store values from pending tool traces", %{
      company: company,
      agent_id: agent_id,
      issue: issue
    } do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)
      secret = "plain-trace-sentinel-value"
      put_company_secret(company, "DEPLOY_VALUE", secret)
      MockAdapter.script(agent_id, issue.id, [:silent])
      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)

        session_id =
          wait_until(fn ->
            assert sid = :sys.get_state(pid).session_id
            sid
          end)

        send(
          pid,
          {:tool_call_detected, session_id,
           %{"id" => "toolu_pending", "name" => "Read", "input" => %{"path" => "lib/foo.ex"}}}
        )

        assert map_size(:sys.get_state(pid).tool_traces) == 1
        send(pid, {:turn_ended_with_error, session_id, {:http_error, 500, "echoed #{secret}"}})
        assert :ok = finish_synthetic_worker(session_id)
        assert :ok = wait_until_stopped(pid)
      end

      assert [trace] = Cympho.ToolCallTraces.list_tool_call_traces(issue_id: issue.id)
      assert trace.status == "error"
      assert trace.tool_result =~ "[REDACTED]"
      refute trace.tool_result =~ secret
    end

    test "retries no-output failures once with the same runtime", %{
      agent_id: agent_id,
      issue: issue
    } do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      retry_result = %{
        "content" => [
          %{
            "type" => "text",
            "text" => """
            Retry completed.

            ```cympho-actions
            {"actions":[{"type":"handoff","role":"cto","reason":"Retry produced useful work that now needs CTO review."}]}
            ```
            """
          }
        ]
      }

      MockAdapter.script(agent_id, issue.id, [
        %{error: :no_output},
        %{result: retry_result}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{adapter: adapter, config: config} ->
             send(test_pid, {:resolved_runtime, adapter, config})
             {:ok, MockAdapter, config}
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        assert :ok = wait_until_stopped(pid)

        assert_received {:resolved_runtime, :claude_code, _primary_config}
        assert_received {:resolved_runtime, :claude_code, _retry_config}

        comments = Comments.list_comments(issue.id)

        assert Enum.any?(comments, &(&1.body =~ "No usable adapter output"))
        assert Enum.any?(comments, &(&1.body =~ "retrying once with the same runtime"))
        assert Enum.any?(comments, &(&1.body =~ "Retry completed."))
        refute Enum.any?(comments, &(&1.body =~ "No adapter output"))

        runs = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
        assert length(runs) == 2
        assert Enum.count(runs, &(&1.status == "failed")) == 1
        assert Enum.count(runs, &(&1.status == "completed")) == 1
      end
    end

    test "no-output retry replaces the heartbeat timer and ignores a stale tick", %{
      agent_id: agent_id,
      issue: issue
    } do
      MockAdapter.script(agent_id, issue.id, [:silent, :silent])
      on_exit(fn -> MockAdapter.clear(agent_id, issue.id) end)
      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn _ -> {:ok, MockAdapter, %{}} end]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)

        first =
          wait_until(fn ->
            state = :sys.get_state(pid)
            assert state.session_id
            assert is_reference(state.heartbeat_timer)
            state
          end)

        assert {:ok, worker} = Cympho.AdapterSessions.owner(first.session_id)
        Process.exit(worker, :kill)
        send(pid, {:turn_ended_with_error, first.session_id, :no_output})

        second =
          wait_until(fn ->
            state = :sys.get_state(pid)
            assert state.no_work_retry_count == 1
            assert state.session_id != first.session_id
            assert is_reference(state.heartbeat_timer)
            state
          end)

        assert Process.read_timer(first.heartbeat_timer) == false
        assert is_integer(Process.read_timer(second.heartbeat_timer))

        send(pid, {:heartbeat_tick, first.heartbeat_token})
        after_stale = :sys.get_state(pid)
        assert after_stale.heartbeat_timer == second.heartbeat_timer
        assert after_stale.adapter_session_misses == second.adapter_session_misses

        Orchestrator.stop(checked_out.id, :operator_stop)
      end
    end

    test "provider fallback replaces its heartbeat timer without a stale liveness miss", %{
      agent: agent,
      issue: issue
    } do
      {:ok, agent} =
        Agents.update_agent(agent, %{
          runtime_config: %{
            "profile_id" => "codex-gpt-5.5",
            "fallback_profile_ids" => ["codex-mini"]
          }
        })

      MockAdapter.script(agent.id, issue.id, [:silent, :silent])
      on_exit(fn -> MockAdapter.clear(agent.id, issue.id) end)
      {:ok, checked_out} = Issues.checkout_issue(issue, agent.id)

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent.id)

        first =
          wait_until(fn ->
            state = :sys.get_state(pid)
            assert state.session_id
            assert is_reference(state.heartbeat_timer)
            state
          end)

        assert {:ok, worker} = Cympho.AdapterSessions.owner(first.session_id)
        Process.exit(worker, :kill)

        send(
          pid,
          {:turn_ended_with_error, first.session_id,
           {:provider_failure, :rate_limited, "HTTP 429 Too Many Requests"}}
        )

        fallback =
          wait_until(fn ->
            state = :sys.get_state(pid)
            assert state.session_id != first.session_id
            assert state.run_id != first.run_id
            assert is_reference(state.heartbeat_timer)
            state
          end)

        assert Process.read_timer(first.heartbeat_timer) == false
        assert is_integer(Process.read_timer(fallback.heartbeat_timer))

        send(pid, {:heartbeat_tick, first.heartbeat_token})
        after_stale = :sys.get_state(pid)
        assert after_stale.heartbeat_timer == fallback.heartbeat_timer
        assert after_stale.adapter_session_misses == fallback.adapter_session_misses

        Orchestrator.stop(checked_out.id, :operator_stop)
      end
    end

    test "releases for redispatch after one malformed-output retry is exhausted", %{
      agent_id: agent_id,
      issue: issue
    } do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      MockAdapter.script(agent_id, issue.id, [
        %{error: {:parse_error, "missing text content"}},
        %{error: {:parse_error, "missing text content"}}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{adapter: adapter, config: config} ->
             send(test_pid, {:resolved_runtime, adapter, config})
             {:ok, MockAdapter, config}
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        assert :ok = wait_until_stopped(pid)

        assert_received {:resolved_runtime, :claude_code, _primary_config}
        assert_received {:resolved_runtime, :claude_code, _retry_config}
        refute_received {:resolved_runtime, :claude_code, _third_config}

        comments = Comments.list_comments(issue.id)

        assert Enum.any?(comments, &(&1.body =~ "No usable adapter output"))
        assert Enum.any?(comments, &(&1.body =~ "malformed adapter output"))
        assert Enum.any?(comments, &(&1.body =~ "Malformed adapter output"))

        runs = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
        assert length(runs) == 2
        assert Enum.all?(runs, &(&1.status == "failed"))

        reloaded = Issues.get_issue!(issue.id)
        assert reloaded.status == :todo
        assert reloaded.assignee_id == agent_id
        assert Enum.any?(comments, &(&1.body =~ "released for redispatch"))

        wakes = Cympho.Wakes.list_issue_wakes(issue.id)

        assert Enum.any?(wakes, fn w ->
                 w.reason == "runtime_retry" and w.status == "pending" and
                   w.agent_id == agent_id
               end)
      end
    end

    test "retries zero-progress stall_timeout once with the same runtime", %{
      agent_id: agent_id,
      issue: issue
    } do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      retry_result = %{
        "content" => [
          %{
            "type" => "text",
            "text" => """
            Retry after stall completed.

            ```cympho-actions
            {"actions":[{"type":"handoff","role":"cto","reason":"Retry produced useful work that now needs CTO review."}]}
            ```
            """
          }
        ]
      }

      MockAdapter.script(agent_id, issue.id, [
        %{error: :stall_timeout},
        %{result: retry_result}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{adapter: adapter, config: config} ->
             send(test_pid, {:resolved_runtime, adapter, config})
             {:ok, MockAdapter, config}
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        assert :ok = wait_until_stopped(pid)

        assert_received {:resolved_runtime, :claude_code, _primary_config}
        assert_received {:resolved_runtime, :claude_code, _retry_config}

        comments = Comments.list_comments(issue.id)

        assert Enum.any?(comments, &(&1.body =~ "No usable adapter output"))
        assert Enum.any?(comments, &(&1.body =~ "retrying once with the same runtime"))
        assert Enum.any?(comments, &(&1.body =~ "stall timeout"))
        assert Enum.any?(comments, &(&1.body =~ "Retry after stall completed."))

        refute Enum.any?(
                 comments,
                 &(&1.body =~ "stopped producing output before the stall timeout")
               )

        runs = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
        assert length(runs) == 2
        assert Enum.count(runs, &(&1.status == "failed")) == 1
        assert Enum.count(runs, &(&1.status == "completed")) == 1
      end
    end

    test "retries zero-progress max_run_timeout once then releases for redispatch when retry also fails",
         %{
           agent_id: agent_id,
           issue: issue
         } do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      MockAdapter.script(agent_id, issue.id, [
        %{error: :max_run_timeout},
        %{error: :max_run_timeout}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{adapter: adapter, config: config} ->
             send(test_pid, {:resolved_runtime, adapter, config})
             {:ok, MockAdapter, config}
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        assert :ok = wait_until_stopped(pid)

        assert_received {:resolved_runtime, :claude_code, _primary_config}
        assert_received {:resolved_runtime, :claude_code, _retry_config}
        refute_received {:resolved_runtime, :claude_code, _third_config}

        comments = Comments.list_comments(issue.id)

        assert Enum.any?(comments, &(&1.body =~ "No usable adapter output"))
        assert Enum.any?(comments, &(&1.body =~ "max run timeout"))
        assert Enum.any?(comments, &(&1.body =~ "exceeded the absolute max run wall clock"))

        runs = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
        assert length(runs) == 2
        assert Enum.all?(runs, &(&1.status == "failed"))

        reloaded = Issues.get_issue!(issue.id)
        assert reloaded.status == :todo
        assert reloaded.assignee_id == agent_id
        assert Enum.any?(comments, &(&1.body =~ "released for redispatch"))

        wakes = Cympho.Wakes.list_issue_wakes(issue.id)

        assert Enum.any?(wakes, fn w ->
                 w.reason == "runtime_retry" and w.status == "pending" and
                   w.agent_id == agent_id
               end)
      end
    end

    test "does not same-runtime-retry stall_timeout after tool progress", %{
      agent_id: agent_id,
      issue: issue
    } do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      # Stay silent so we can inject a tool call (progress) then stall.
      MockAdapter.script(agent_id, issue.id, [:silent])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{adapter: adapter, config: config} ->
             send(test_pid, {:resolved_runtime, adapter})
             {:ok, MockAdapter, config}
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)

        session_id =
          Enum.reduce_while(1..50, nil, fn _, _ ->
            case :sys.get_state(pid) do
              %{session_id: sid} when not is_nil(sid) ->
                {:halt, sid}

              _ ->
                Process.sleep(20)
                {:cont, nil}
            end
          end)

        assert is_reference(session_id) or is_binary(session_id)

        send(
          pid,
          {:tool_call_detected, session_id,
           %{"id" => "toolu_progress", "name" => "Read", "input" => %{"path" => "lib/foo.ex"}}}
        )

        state = :sys.get_state(pid)
        assert map_size(state.tool_traces) > 0

        send(pid, {:turn_ended_with_error, session_id, :stall_timeout})
        assert :ok = finish_synthetic_worker(session_id)
        assert :ok = wait_until_stopped(pid)

        assert_received {:resolved_runtime, :claude_code}
        refute_received {:resolved_runtime, _}

        comments = Comments.list_comments(issue.id)
        refute Enum.any?(comments, &(&1.body =~ "retrying once with the same runtime"))

        assert Enum.any?(
                 comments,
                 &(&1.body =~ "stopped producing output before the stall timeout")
               )

        assert Issues.get_issue!(issue.id).status == :blocked

        runs = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
        assert length(runs) == 1
        assert Enum.all?(runs, &(&1.status == "failed"))
      end
    end

    test "blocks runtime failures after the issue row changes concurrently", %{
      agent_id: agent_id,
      issue: issue
    } do
      session_id = "session-stale-runtime-failure"
      run_id = Ecto.UUID.generate()

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id -> {:ok, %{id: run_id}} end,
           start_run: fn _ -> :ok end,
           fail_run: fn run, _reason, _usage -> {:ok, Map.put(run, :status, "failed")} end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(session_id, recipient_pid, opts)
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert wait_for_session_id(pid, session_id)

        {:ok, _updated} = Issues.update_issue(issue, %{description: "Concurrent owner edit"})

        send(
          pid,
          {:turn_ended_with_error, session_id,
           {:runtime_failure, :permission_blocked, "Commands require approval"}}
        )

        assert :ok = finish_synthetic_worker(session_id)

        assert :ok = wait_until_stopped(pid)
        assert Issues.get_issue!(issue.id).status == :blocked

        assert Enum.any?(Comments.list_comments(issue.id), fn comment ->
                 comment.body =~ "Runtime blocked"
               end)
      end
    end

    test "retriable action-contract failures keep assignment and fail the run without force-parking",
         %{
           agent_id: agent_id,
           issue: issue
         } do
      session_id = "session-action-exec-failure"
      run_id = Ecto.UUID.generate()

      {:ok, issue} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: agent_id
        })

      result = %{
        "content" => [
          %{
            "type" => "text",
            "text" => """
            I am approving this.

            ```cympho-actions
            {"actions":[{"type":"approve_issue","comment":"Approved."}]}
            ```
            """
          }
        ]
      }

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id, status: "running", agent_id: agent_id}} end,
           get_run: fn ^run_id ->
             {:ok, %{id: run_id, status: "running", agent_id: agent_id, issue_id: issue.id}}
           end,
           start_run: fn _ -> :ok end,
           fail_run: fn run, reason, _usage ->
             send(self(), {:run_failed_reason, reason})
             {:ok, Map.merge(run, %{status: "failed", error_reason: inspect(reason)})}
           end,
           complete_run: fn _run, _attrs -> {:ok, %{id: run_id}} end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(session_id, recipient_pid, opts)
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert wait_for_session_id(pid, session_id)
        send(pid, {:turn_completed, session_id, result})
        assert :ok = finish_synthetic_worker(session_id)
        assert :ok = wait_until_stopped(pid)

        comments = Comments.list_comments(issue.id)

        # Specific rejection comment from AgentActions (not a force-park comment).
        assert Enum.any?(comments, fn comment ->
                 comment.author_type == "system" and
                   comment.body =~ "only CEO/CTO agents may emit approve_issue"
               end)

        refute Enum.any?(comments, fn comment ->
                 comment.author_type == "system" and
                   comment.body =~ "action execution failed: :unauthorized_action"
               end)

        refute Enum.any?(comments, fn comment ->
                 comment.author_type == "system" and
                   comment.body =~ "did not include a valid cympho-actions block"
               end)

        reloaded = Issues.get_issue!(issue.id)
        refute reloaded.status == :blocked
        assert reloaded.assignee_id == agent_id
        assert Repo.get!(Agent, agent_id).no_progress_failure_count == 1
      end
    end

    test "marks no-progress action-contract turns as failed runs without force-parking", %{
      agent_id: agent_id,
      issue: issue
    } do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      {:ok, issue} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: agent_id
        })

      result = %{
        "content" => [
          %{
            "type" => "text",
            "text" => """
            I added a note and will keep working.

            ```cympho-actions
            {"actions":[{"type":"comment","body":"Still working; no handoff or blocker yet."}]}
            ```
            """
          }
        ]
      }

      MockAdapter.script(agent_id, issue.id, [%{result: result}])

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{config: config} -> {:ok, MockAdapter, config} end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert :ok = wait_until_stopped(pid)

        [run] = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)

        assert run.status == "failed"
        assert run.error_reason == "Agent action contract failed"
        assert run.log_excerpt == ":unresolved_current_issue"
        assert run.run_metadata["adapter_error"]["category"] == "action_contract_failed"

        reloaded = Issues.get_issue!(issue.id)
        # Retriable: checkout released to :todo, assignee kept for self-heal.
        refute reloaded.status == :blocked
        assert reloaded.assignee_id == agent_id
        assert Repo.get!(Agent, agent_id).no_progress_failure_count == 1

        assert Enum.any?(Comments.list_comments(issue.id), fn comment ->
                 comment.author_type == "system" and
                   comment.body =~ "Agent actions did not resolve the current issue." and
                   comment.body =~ "Emit a resolving action" and
                   comment.body =~ "Assignment is kept"
               end)
      end
    end

    test "pauses agent and parks with blocker_packet after N consecutive contract failures", %{
      agent_id: agent_id,
      company: company
    } do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      no_progress_result = %{
        "content" => [
          %{
            "type" => "text",
            "text" => """
            I left a note and will keep going.

            ```cympho-actions
            {"actions":[{"type":"comment","body":"Still working; no resolving action yet."}]}
            ```
            """
          }
        ]
      }

      {:ok, queued_issue} =
        Issues.create_issue(%{
          title: "Queued no-progress work",
          description: "Should not keep waking after no-progress breaker trips.",
          company_id: company.id,
          status: :todo,
          assignee_id: agent_id,
          assigned_role: "engineer"
        })

      {:ok, queued_wake} =
        Wakes.do_wake_agent(agent_id, queued_issue.id, "manual_dispatch", "system", nil, %{
          "source" => "no-progress-test"
        })

      issues =
        for i <- 1..3 do
          {:ok, issue_i} =
            Issues.create_issue(%{
              title: "No-progress issue #{i}",
              description: "Test no-progress circuit breaker",
              company_id: company.id,
              assigned_role: "engineer"
            })

          {:ok, issue_i} =
            Issues.update_issue(issue_i, %{
              status: :in_progress,
              assignee_id: agent_id
            })

          MockAdapter.script(agent_id, issue_i.id, [%{result: no_progress_result}])

          goal_run_mock_session!(issue_i, agent_id)

          Issues.get_issue!(issue_i.id)
        end

      [first, second, last_issue] = issues

      # First two retriable failures keep assignment; only the Nth parks.
      refute first.status == :blocked
      assert first.assignee_id == agent_id
      refute second.status == :blocked
      assert second.assignee_id == agent_id

      assert last_issue.status == :blocked
      assert is_nil(last_issue.assignee_id)
      assert last_issue.monitor_state["blocker_packet"]["schema"] == "cympho.blocker_packet.v1"
      assert last_issue.monitor_state["blocker_packet"]["kind"] == "other"

      assert last_issue.monitor_state["blocker_packet"]["cause"] =~
               "consecutive non-resolving or contract-invalid"

      assert last_issue.monitor_state["blocker_packet"]["attempted_fix"] ==
               "Server rejection comments listed the contract repair; agent did not self-correct in time."

      reloaded_agent = Repo.get!(Agent, agent_id)
      assert reloaded_agent.no_progress_failure_count == 0
      assert reloaded_agent.status == :paused
      assert reloaded_agent.governance_status == "paused"
      assert reloaded_agent.pause_reason =~ "No-progress circuit breaker paused this agent"
      assert reloaded_agent.pause_reason =~ "3 consecutive no-progress turns"

      reloaded_wake = Wakes.get_agent_wake!(queued_wake.id)
      assert reloaded_wake.status == "cancelled"
      assert reloaded_wake.last_error =~ "No-progress circuit breaker paused this agent"
      assert is_nil(Issues.get_issue!(queued_issue.id).assignee_id)

      assert Enum.any?(Comments.list_comments(last_issue.id), fn comment ->
               comment.author_type == "system" and
                 comment.body =~ "No-progress circuit breaker paused this agent" and
                 comment.body =~
                   ~r/3 consecutive no-progress turns and cancelled [1-9]\d* queued wakes?\./
             end)
    end

    for status <- [:cancelled, :done] do
      @tag terminal_status: status
      test "third contract failure leaves an issue that became #{status} during the turn closed",
           %{agent: agent, issue: issue, terminal_status: status} do
        MockAdapter.clear()
        on_exit(fn -> MockAdapter.clear() end)

        {:ok, _agent} = Agents.update_agent(agent, %{no_progress_failure_count: 2})
        {:ok, checked_out} = Issues.checkout_issue(issue, agent)
        MockAdapter.script(agent.id, issue.id, [%{result: %{"result" => "No action block."}}])

        with_mocks([
          {Cympho.Adapters, [],
           [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]},
          {Cympho.HeartbeatEngine, [:passthrough],
           [
             fail_run: fn run, reason, usage ->
               result = :meck.passthrough([run, reason, usage])

               if run.issue_id == issue.id do
                 {:ok, _} = Issues.update_issue(Issues.get_issue!(issue.id), %{status: status})
               end

               result
             end
           ]}
        ]) do
          assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent.id)
          assert :ok = wait_until_stopped(pid)
        end

        assert [%Run{status: "failed"}] = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
        assert Repo.get!(Agent, agent.id).status == :paused

        assert Enum.any?(Comments.list_comments(issue.id), fn comment ->
                 comment.author_type == "system" and
                   comment.body =~ "No-progress circuit breaker paused this agent"
               end)

        reloaded = Issues.get_issue!(issue.id)
        assert reloaded.status == status
        refute Map.has_key?(reloaded.monitor_state || %{}, "blocker_packet")
      end
    end

    test "invalid blocker_kind is retriable: keeps assignment, fails run, lists allowed kinds", %{
      company: company
    } do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      {:ok, ceo} =
        Agents.create_agent(%{
          name: "Blocker Kind CEO",
          role: "ceo",
          company_id: company.id,
          adapter: :claude_code,
          adapter_type: "claude_code"
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Needs a clean block",
          description: "CEO will emit an invalid blocker_kind.",
          company_id: company.id,
          status: :in_progress,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      reason =
        "Cause: owner must clarify success metric.\\nAttempted fix: re-read the brief.\\nNeeds: owner metric.\\nCurrent state: paused.\\nNext decision: wait for owner.\\nRestart packet: resume after metric is named."

      result = %{
        "content" => [
          %{
            "type" => "text",
            "text" => """
            Blocking for owner input.

            ```cympho-actions
            {"actions":[{"type":"block_issue","reason":"#{reason}","blocker_kind":"made_up_kind"}]}
            ```
            """
          }
        ]
      }

      MockAdapter.script(ceo.id, issue.id, [%{result: result}])

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{config: config} -> {:ok, MockAdapter, config} end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, ceo.id)
        assert :ok = wait_until_stopped(pid)

        reloaded = Issues.get_issue!(issue.id)
        refute reloaded.status == :blocked
        assert reloaded.assignee_id == ceo.id

        [run] = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
        assert run.status == "failed"
        assert run.run_metadata["adapter_error"]["category"] == "action_contract_failed"

        assert Enum.any?(Comments.list_comments(issue.id), fn comment ->
                 comment.author_type == "system" and
                   comment.body =~ "unknown blocker_kind" and
                   comment.body =~ "Allowed kinds:" and
                   comment.body =~ "owner_input_needed"
               end)
      end
    end

    test "resolving action resets no-progress failure count", %{
      agent: agent,
      agent_id: agent_id,
      issue: issue
    } do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      {:ok, _agent} = Agents.update_agent(agent, %{no_progress_failure_count: 2})

      {:ok, issue} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: agent_id
        })

      result = %{
        "content" => [
          %{
            "type" => "text",
            "text" => """
            I found this needs CTO review and routed it cleanly.

            ```cympho-actions
            {"actions":[{"type":"handoff","role":"cto","reason":"Needs CTO synthesis before more delivery work continues."}]}
            ```
            """
          }
        ]
      }

      MockAdapter.script(agent_id, issue.id, [%{result: result}])

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{config: config} -> {:ok, MockAdapter, config} end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert :ok = wait_until_stopped(pid)

        reloaded_agent = Repo.get!(Agent, agent_id)
        assert reloaded_agent.no_progress_failure_count == 0
        assert reloaded_agent.status == :idle
        assert reloaded_agent.governance_status == "active"
      end
    end
  end

  test "a result error clears the adapter-resolution failure streak", %{
    agent: agent,
    issue: issue
  } do
    {:ok, %{adapter_failure_count: 2}} = Agents.update_agent(agent, %{adapter_failure_count: 2})
    {:ok, checked_out} = Issues.checkout_issue(issue, agent.id)
    session_id = make_ref()
    session = %Orchestrator{issue: checked_out, agent_id: agent.id, session_id: session_id}
    message = {:turn_ended_with_error, session_id, {:result_error, "error_max_turns"}}

    assert {:stop, :normal, _session} = Orchestrator.handle_info(message, session)
    assert Repo.get!(Agent, agent.id).adapter_failure_count == 0
  end

  test "a failure of another kind leaves the adapter-resolution failure streak alone", %{
    agent: agent,
    issue: issue
  } do
    {:ok, %{adapter_failure_count: 2}} = Agents.update_agent(agent, %{adapter_failure_count: 2})
    {:ok, checked_out} = Issues.checkout_issue(issue, agent.id)
    session_id = make_ref()
    session = %Orchestrator{issue: checked_out, agent_id: agent.id, session_id: session_id}
    message = {:turn_ended_with_error, session_id, {:exit_code, 1}}

    assert {:stop, :normal, _session} = Orchestrator.handle_info(message, session)
    assert Repo.get!(Agent, agent.id).adapter_failure_count == 2
  end

  describe "no_adapter_available error path" do
    test "increments adapter failure counter on agent row", %{
      agent_id: agent_id,
      issue: issue
    } do
      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:error, :no_adapter_available} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           get_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           fail_run: fn _run, _reason, _usage -> :ok end
         ]},
        {Cympho.Comments, [],
         [
           cut_stored_body: fn body -> body end,
           create_comment: fn _ -> {:ok, %{}} end
         ]}
      ]) do
        {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        # The orchestrator persists the failure counter and then stops, so
        # awaiting its exit is a deterministic sync point.
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000

        # Counter is now persisted on the agent row
        agent = Repo.get!(Agent, agent_id)
        assert agent.adapter_failure_count >= 1
      end
    end

    test "pauses agent after reaching 3 consecutive adapter resolution failures", %{
      agent_id: agent_id,
      company: company
    } do
      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:error, :no_adapter_available} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           get_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           fail_run: fn _run, _reason, _usage -> :ok end
         ]},
        {Cympho.Comments, [],
         [
           cut_stored_body: fn body -> body end,
           create_comment: fn _ -> {:ok, %{}} end
         ]}
      ]) do
        # Trigger 3 failures with different issues
        for i <- 1..3 do
          {:ok, issue_i} =
            Issues.create_issue(%{
              title: "Issue #{i}",
              description: "Test",
              company_id: company.id,
              assigned_role: "engineer"
            })

          {:ok, pid} = Orchestrator.start_and_run(issue_i, agent_id)
          # Each failed resolution persists its counter update before the
          # orchestrator stops — await the exit instead of sleeping.
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
        end

        agent = Repo.get!(Agent, agent_id)
        assert agent.adapter_failure_count == 0
        assert agent.status == :paused
        assert agent.governance_status == "paused"
        assert agent.pause_reason =~ "Adapter circuit breaker paused this agent"
        assert agent.pause_reason =~ "3 consecutive adapter resolution failures"
      end
    end
  end

  describe "unavailable adapter error path" do
    test "comments with the reason, counts toward the circuit breaker and releases the issue",
         %{agent_id: agent_id, issue: issue} do
      test_pid = self()
      reason = "bubblewrap (bwrap) was not found; Codex runs require OS-level containment"

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:error, {:no_adapter_available, [codex: reason]}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           get_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           fail_run: fn _run, _reason, _usage -> :ok end
         ]},
        {Cympho.Comments, [],
         [
           cut_stored_body: fn body -> body end,
           create_comment: fn attrs ->
             send(test_pid, {:comment, attrs})
             {:ok, %{}}
           end
         ]}
      ]) do
        {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000

        assert_received {:comment, %{body: body}}
        assert body =~ reason

        # Handled like :no_adapter_available: the issue is released for retry
        # rather than blocked, and the failure feeds the circuit breaker.
        assert Issues.get_issue!(issue.id).status == :todo
        assert Repo.get!(Agent, agent_id).adapter_failure_count >= 1
      end
    end
  end

  describe "config_invalid error path" do
    test "comments with validation errors and releases issue for retry", %{
      agent_id: agent_id,
      issue: issue
    } do
      errors = [
        {:claude_code, "stall_timeout must be a positive integer"},
        {:http, "api_key is required"}
      ]

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:error, {:config_invalid, errors}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           get_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           fail_run: fn _run, _reason, _usage -> :ok end
         ]},
        {Cympho.Comments, [],
         [
           cut_stored_body: fn body -> body end,
           create_comment: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end
         ]}
      ]) do
        {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        # The orchestrator comments on config_invalid and then stops — await
        # the exit instead of sleeping.
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000

        assert_called(Cympho.Comments.create_comment(:_))
      end
    end
  end

  describe "whereis/1" do
    test "returns nil for non-existent orchestrator" do
      assert nil == Orchestrator.whereis("non-existent-issue")
    end

    test "returns pid for active orchestrator", %{
      issue_id: issue_id,
      agent_id: agent_id,
      issue: issue
    } do
      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           get_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           start_run: fn _ -> :ok end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(make_ref(), recipient_pid, opts)
           end
         ]}
      ]) do
        {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert pid == Orchestrator.whereis(issue_id)

        Orchestrator.stop(issue_id)
      end
    end
  end

  describe "start_and_run/2" do
    test "returns pid when orchestrator already running", %{
      issue_id: issue_id,
      agent_id: agent_id,
      issue: issue
    } do
      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           get_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           start_run: fn _ -> :ok end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(make_ref(), recipient_pid, opts)
           end
         ]}
      ]) do
        {:ok, pid1} = Orchestrator.start_and_run(issue, agent_id)
        # Concurrent start returns the already-existing pid (atomic via Registry)
        assert {:ok, ^pid1} = Orchestrator.start_and_run(issue, agent_id)

        Orchestrator.stop(issue_id)
      end
    end
  end

  describe "subscribe/1" do
    test "subscribes to orchestrator events for an issue", %{issue_id: issue_id} do
      topic = "orchestrator:#{issue_id}"

      assert :ok = Orchestrator.subscribe(issue_id)

      Phoenix.PubSub.broadcast(Cympho.PubSub, topic, :test_subscription)
      assert_receive :test_subscription

      Phoenix.PubSub.unsubscribe(Cympho.PubSub, topic)
    end
  end

  describe "robustness" do
    test "caller death does not kill an in-flight session (no start link)", %{
      agent_id: agent_id,
      issue: issue
    } do
      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           get_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
           start_run: fn _ -> :ok end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(make_ref(), recipient_pid, opts)
           end
         ]}
      ]) do
        parent = self()

        caller =
          spawn(fn ->
            {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
            send(parent, {:started, pid})
            exit(:crashed_caller)
          end)

        caller_ref = Process.monitor(caller)
        assert_receive {:started, orchestrator_pid}, 1_000
        assert_receive {:DOWN, ^caller_ref, :process, ^caller, :crashed_caller}, 1_000

        # The orchestrator must survive its caller's abnormal exit. If it
        # were linked, the exit signal would arrive within this window.
        orch_ref = Process.monitor(orchestrator_pid)
        refute_receive {:DOWN, ^orch_ref, :process, ^orchestrator_pid, _}, 100
        assert Process.alive?(orchestrator_pid)

        Orchestrator.stop(issue.id)
      end
    end

    test "stale adapter-session messages are ignored after a retry swaps sessions", %{
      agent_id: agent_id,
      issue: issue
    } do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      retry_result = %{
        "content" => [
          %{
            "type" => "text",
            "text" => """
            Retry completed.

            ```cympho-actions
            {"actions":[{"type":"handoff","role":"cto","reason":"Retry produced useful work that now needs CTO review."}]}
            ```
            """
          }
        ]
      }

      # First attempt fails with no_output (triggers the same-runtime retry);
      # the second attempt goes :silent so the orchestrator stays alive while
      # we inject a stale message from the first session.
      MockAdapter.script(agent_id, issue.id, [
        %{error: :no_output},
        %{result: retry_result}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn %{config: config} -> {:ok, MockAdapter, config} end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        assert :ok = wait_until_stopped(pid)

        runs = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
        assert Enum.count(runs, &(&1.status == "failed")) == 1
        assert Enum.count(runs, &(&1.status == "completed")) == 1
      end
    end

    test "stale session error does not double-fail the current attempt", %{
      agent_id: agent_id,
      issue: issue
    } do
      session_id = "session-current"
      run_id = Ecto.UUID.generate()
      test_pid = self()

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id -> {:ok, %{id: run_id}} end,
           start_run: fn _ -> :ok end,
           fail_run: fn _run, reason, _usage ->
             send(test_pid, {:run_failed, reason})
             {:ok, %{id: run_id}}
           end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(session_id, recipient_pid, opts)
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert wait_for_session_id(pid, session_id)

        # A late error from a PREVIOUS adapter session must be dropped.
        # :sys.get_state blocks until the message has been handled.
        send(pid, {:turn_ended_with_error, "session-stale-old", :stall_timeout})
        _ = :sys.get_state(pid)

        assert Process.alive?(pid)
        refute_received {:run_failed, _reason}

        Orchestrator.stop(issue.id)
      end
    end

    test "comment failure during session failure still blocks the issue and idles the agent",
         %{
           agent_id: agent_id,
           issue: issue
         } do
      session_id = "session-comment-crash"
      run_id = Ecto.UUID.generate()

      {:ok, issue} =
        Issues.update_issue(issue, %{status: :in_progress, assignee_id: agent_id})

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id -> {:ok, %{id: run_id}} end,
           start_run: fn _ -> :ok end,
           fail_run: fn _run, _reason, _usage -> {:ok, %{id: run_id}} end
         ]},
        {Cympho.Comments, [],
         [
           cut_stored_body: fn body -> body end,
           create_comment: fn _ -> {:error, :database_down} end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(session_id, recipient_pid, opts)
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert wait_for_session_id(pid, session_id)

        send(pid, {:turn_ended_with_error, session_id, {:exit_code, 1}})
        assert :ok = finish_synthetic_worker(session_id)
        assert :ok = wait_until_stopped(pid)

        # Despite the comment failing, the issue must be parked and the
        # agent released — no stuck :in_progress state.
        assert Issues.get_issue!(issue.id).status == :blocked
        assert Repo.get!(Agent, agent_id).status == :idle
      end
    end

    test "company pause during a session cancels the adapter session and the run", %{
      company: company,
      agent: agent,
      issue: issue
    } do
      shutdown_suspend_app_dispatcher!()
      session_id = "session-company-paused-tick-#{issue.id}"
      parent = self()
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      cwd = Path.join("/tmp", "cympho-company-pause-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(cwd) end)
      File.mkdir_p!(cwd)
      assert Cympho.Workspace.safe_host_cwd?(cwd)

      {:ok, checked_out} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: agent.id,
          checked_out_at: now,
          started_at: now
        })

      with_mocks([
        {Cympho.Adapters, [],
         [resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             Cympho.AdapterSessions.spawn_registered(session_id, opts, fn ->
               receive do
                 {:cancel_session, ^session_id, reason} ->
                   send(parent, {:adapter_session_cancelled, reason})
               end
             end)

             send(recipient_pid, {:session_started, session_id})
             session_id
           end
         ]}
      ]) do
        with_shutdown_controller(checked_out, agent.id, cwd, session_id, fn pid ->
          bound = Issues.get_issue!(issue.id)
          run_id = bound.checkout_run_id
          assert is_binary(run_id)
          assert bound.status == :in_progress
          assert bound.assignee_id == agent.id
          refute is_nil(bound.checked_out_at)
          assert Repo.get!(Run, run_id).status == "running"

          monitor_ref = Process.monitor(pid)
          {:ok, _} = Agents.update_agent_status(Repo.get!(Agent, agent.id), %{status: :running})
          assert Repo.get!(Agent, agent.id).status == :running
          {:ok, _paused} = Companies.execute_company_update(company, %{status: "paused"})
          send(pid, :heartbeat_tick)

          assert_receive {:DOWN, ^monitor_ref, :process, ^pid, {:shutdown, :company_paused}},
                         5_000

          assert_receive {:adapter_session_cancelled, {:shutdown, :company_paused}}, 1_000
          assert Repo.get!(Run, run_id).status == "cancelled"
          assert Repo.get!(Agent, agent.id).status == :running
          released = Issues.get_issue!(issue.id)
          assert released.status == :todo
          assert released.assignee_id == agent.id
          assert is_nil(released.checkout_run_id)
          assert is_nil(released.checked_out_at)
        end)
      end
    end

    test "dead adapter worker is detected by session liveness and fails the run", %{
      agent_id: agent_id,
      issue: issue
    } do
      session_id = "session-dead-worker"
      run_id = Ecto.UUID.generate()

      {:ok, issue} =
        Issues.update_issue(issue, %{status: :in_progress, assignee_id: agent_id})

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id -> {:ok, %{id: run_id, status: "running"}} end,
           start_run: fn _ -> :ok end,
           record_heartbeat: fn _ -> {:ok, %{id: run_id}} end,
           fail_run: fn _run, _reason, _usage -> {:ok, %{id: run_id, status: "failed"}} end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, _opts ->
             # Worker registers, then dies WITHOUT sending a terminal
             # message — the classic zombie session.
             _worker =
               Cympho.AdapterSessions.spawn_registered(session_id, fn ->
                 Process.sleep(:infinity)
               end)

             send(recipient_pid, {:session_started, session_id})
             session_id
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert wait_for_session_id(pid, session_id)
        assert eventually_adapter_session_registered?(session_id)

        # Kill the worker (unregisters via monitor in AdapterSessions).
        %{sessions: sessions} = :sys.get_state(Cympho.AdapterSessions)
        %{pid: worker} = Map.fetch!(sessions, session_id)
        Process.exit(worker, :kill)
        assert eventually_adapter_session_unregistered?(session_id)

        # Adoption arms liveness immediately; two consecutive misses trip the
        # detector even when the worker dies before the first heartbeat tick.
        send(pid, :heartbeat_tick)
        _ = :sys.get_state(pid)
        send(pid, :heartbeat_tick)

        assert :ok = wait_until_stopped(pid)
        assert Issues.get_issue!(issue.id).status == :blocked
      end
    end
  end

  describe "heartbeat honesty on session end" do
    test "completed turn stamps last_heartbeat_at and leaves agent idle", %{
      agent_id: agent_id,
      agent: agent,
      issue: issue
    } do
      assert is_nil(agent.last_heartbeat_at)
      session_id = "session-hb-complete"
      run_id = Ecto.UUID.generate()

      result = %{
        "result" => """
        Delivered.

        ```cympho-actions
        {"actions":[{"type":"comment","body":"[owner_update] What happened: finished the turn."}]}
        ```
        """
      }

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id -> {:ok, %{id: run_id}} end,
           start_run: fn _ -> :ok end,
           complete_run: fn _run, _attrs -> {:ok, %{id: run_id}} end,
           fail_run: fn _run, _reason, _usage -> {:ok, %{id: run_id}} end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(session_id, recipient_pid, opts)
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert wait_for_session_id(pid, session_id)
        send(pid, {:turn_completed, session_id, result})
        assert :ok = finish_synthetic_worker(session_id)
        assert :ok = wait_until_stopped(pid)

        reloaded = Repo.get!(Agent, agent_id)
        assert reloaded.status == :idle
        assert reloaded.last_heartbeat_at != nil
      end
    end

    test "failed turn stamps last_heartbeat_at and leaves agent idle", %{
      agent_id: agent_id,
      agent: agent,
      issue: issue
    } do
      assert is_nil(agent.last_heartbeat_at)
      session_id = "session-hb-fail"
      run_id = Ecto.UUID.generate()

      {:ok, issue} =
        Issues.update_issue(issue, %{status: :in_progress, assignee_id: agent_id})

      with_mocks([
        {Cympho.Adapters, [],
         [
           resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
         ]},
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           create_run: fn _ -> {:ok, %{id: run_id}} end,
           get_run: fn ^run_id -> {:ok, %{id: run_id}} end,
           start_run: fn _ -> :ok end,
           fail_run: fn _run, _reason, _usage -> {:ok, %{id: run_id}} end
         ]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(session_id, recipient_pid, opts)
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
        assert wait_for_session_id(pid, session_id)

        send(pid, {:turn_ended_with_error, session_id, {:exit_code, 1}})
        assert :ok = finish_synthetic_worker(session_id)
        assert :ok = wait_until_stopped(pid)

        reloaded = Repo.get!(Agent, agent_id)
        assert reloaded.status == :idle
        assert reloaded.last_heartbeat_at != nil
      end
    end
  end

  describe "unexpected messages" do
    test "catch-all handle_info and handle_cast keep the orchestrator alive", %{
      issue: issue,
      agent_id: agent_id,
      issue_id: issue_id
    } do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_mocks([
            {Cympho.Adapters, [],
             [
               resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end
             ]},
            {Cympho.HeartbeatEngine, [:passthrough],
             [
               create_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
               get_run: fn _ -> {:ok, %{id: Ecto.UUID.generate()}} end,
               start_run: fn _ -> :ok end
             ]},
            {Cympho.AgentRunner, [],
             [
               run: fn _issue, _agent_id, recipient_pid, opts ->
                 registered_session(make_ref(), recipient_pid, opts)
               end
             ]}
          ]) do
            {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
            send(pid, :random_garbage_msg)
            GenServer.cast(pid, :random_garbage_cast)
            # Sync through the GenServer so both messages have been processed.
            _ = :sys.get_state(pid)
            assert Process.alive?(pid)
            Orchestrator.stop(issue_id)
          end
        end)

      assert log =~ "Unexpected message"
      assert log =~ "Unexpected cast"
      assert log =~ "random_garbage_msg"
      assert log =~ "random_garbage_cast"
    end
  end

  describe "engine run start" do
    test "logs and stops before adapter dispatch when start_run loses a CAS race", %{
      issue: issue,
      agent_id: agent_id,
      issue_id: issue_id
    } do
      run = %{
        id: Ecto.UUID.generate(),
        status: "running",
        adapter: "claude_code",
        agent_id: agent_id,
        issue_id: issue_id
      }

      test_pid = self()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_mocks([
            {Cympho.Adapters, [],
             [
               resolve: fn _ -> {:ok, MockAdapter, %{}} end
             ]},
            {Cympho.HeartbeatEngine, [:passthrough],
             [
               create_run: fn _ -> {:ok, run} end,
               get_run: fn _ -> {:ok, run} end,
               start_run: fn _ -> {:error, {:invalid_status, "running"}} end
             ]},
            {MockAdapter, [:passthrough],
             [
               run: fn _issue, _agent_id, _pid, _opts ->
                 send(test_pid, :adapter_called_after_start_race)
                 make_ref()
               end
             ]}
          ]) do
            {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)
            assert :ok = wait_until_stopped(pid)
            refute_received :adapter_called_after_start_race
          end
        end)

      assert log =~ "adapter dispatch aborted"
      assert log =~ "engine run did not start"
    end
  end

  describe "stored agent comments" do
    test "a 1 MB reply keeps both ends within 64 KB and its actions still run", %{
      agent_id: agent_id,
      issue: issue
    } do
      marker = "\n\n[Comment cut at 64 KB for storage.]\n\n"

      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      # 42 bytes x 25_000 lines = 1_050_000 bytes of prose, then the actions
      # block at the very end, which is kept in the stored ending.
      reply =
        "Large reply start.\n" <>
          String.duplicate("Long agent output line for the size test.\n", 25_000) <>
          "\n```cympho-actions\n" <>
          ~s({"actions":[{"type":"comment","body":"Actions ran after the cut."}]}) <>
          "\n```\n"

      assert byte_size(reply) > 1_048_576

      MockAdapter.script(agent_id, issue.id, [
        %{result: %{"content" => [%{"type" => "text", "text" => reply}]}}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        assert :ok = wait_until_stopped(pid)
      end

      comments = Comments.list_comments(issue.id)

      assert [stored] = Enum.filter(comments, &String.starts_with?(&1.body, "Large reply start."))
      assert stored.author_type == "agent"
      assert byte_size(stored.body) <= 65_536
      assert String.ends_with?(stored.body, binary_part(reply, byte_size(reply) - 32_749, 32_749))
      assert stored.body =~ marker

      # The full reply still reached the action parser.
      assert Enum.any?(comments, &(&1.body == "Actions ran after the cut."))
    end

    test "actions in the removed middle still run on the full reply", %{
      agent_id: agent_id,
      issue: issue
    } do
      marker = "\n\n[Comment cut at 64 KB for storage.]\n\n"

      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      before_actions =
        "Middle block reply start.\n" <>
          String.duplicate("Long agent output line for the size test.\n", 12_500)

      action_block =
        "\n```cympho-actions\n" <>
          ~s({"actions":[{"type":"comment","body":"Actions ran from the removed middle."}]}) <>
          "\n```\n"

      after_actions = String.duplicate("Ordinary prose after the action block.\n", 15_000)
      reply = before_actions <> action_block <> after_actions

      assert byte_size(reply) > 1_048_576
      assert byte_size(before_actions) > 32_748
      assert byte_size(after_actions) > 32_749

      MockAdapter.script(agent_id, issue.id, [
        %{result: %{"content" => [%{"type" => "text", "text" => reply}]}}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
        assert :ok = wait_until_stopped(pid)
      end

      comments = Comments.list_comments(issue.id)

      assert [stored] =
               Enum.filter(comments, &String.starts_with?(&1.body, "Middle block reply start."))

      assert stored.author_type == "agent"
      assert byte_size(stored.body) <= 65_536
      assert stored.body =~ marker
      refute stored.body =~ "cympho-actions"
      refute stored.body =~ "Actions ran from the removed middle."

      assert Enum.any?(comments, &(&1.body == "Actions ran from the removed middle."))
    end

    test "the session state does not hold the task's comments", %{
      agent_id: agent_id,
      issue: issue
    } do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      {:ok, _note} =
        Comments.create_comment(%{
          body: "Earlier owner note",
          author_type: "user",
          author_id: "owner-1",
          issue_id: issue.id
        })

      MockAdapter.script(agent_id, issue.id, [:silent])
      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      # The checkout preloads every comment on the task.
      assert [%Comments.Comment{body: "Earlier owner note"}] = checked_out.comments

      wake = budget_wake!(agent_id, issue.id, "issue_children_completed")

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
      ]) do
        assert {:ok, pid} =
                 Orchestrator.start_and_run(checked_out, agent_id, input_budget_bytes: 100_000)

        try do
          wait_until(fn -> assert :sys.get_state(pid).session_id end)
          assert Wakes.get_agent_wake!(wake.id).status == "consumed"
          assert %Ecto.Association.NotLoaded{} = :sys.get_state(pid).issue.comments
        after
          send(pid, {:stop_orchestrator, :normal})
          assert :ok = wait_until_stopped(pid)
        end
      end
    end
  end

  describe "seed parking under a running run" do
    setup do
      %{company: company, goal: goal, ceo: ceo} = Cympho.GoalRunsFixtures.mission_company!()

      # The launch roster's $100 block policy refuses runtimes that report no
      # cost; the scripted adapter reports none, so bill the CEO flat-rate (as
      # orchestrator_prompt_budget_test.exs does).
      {:ok, ceo} =
        Agents.update_agent(ceo, %{
          config: Map.put(ceo.config || %{}, "billing_mode", "flat_rate")
        })

      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      seed_text =
        "Seeding the next slice of the goal.\n\n```cympho-actions\n" <>
          Jason.encode!(%{
            "actions" => [
              %{
                "type" => "comment",
                "body" =>
                  "[owner_update] What happened: seeded the referral program as the next slice."
              },
              %{
                "type" => "seed_mission_issues",
                "goal_id" => goal.id,
                "initiatives" => [
                  %{
                    "title" => "Launch the referral program",
                    "description" =>
                      "Context: activation drops before the aha moment.\nDefinition of done: the referral flow is ready for CTO spec review.\nEvidence to inspect: activation baseline, proposed funnel, and owner-facing success signal.",
                    "role" => "product_manager",
                    "priority" => "high"
                  }
                ]
              }
            ]
          }) <> "\n```\n"

      %{
        run_company: company,
        run_goal: goal,
        run_ceo: ceo,
        seed_result: %{"content" => [%{"type" => "text", "text" => seed_text}]}
      }
    end

    test "a seed with one new task completes the run, keeps the strike count at 0 and parks the planning task",
         %{run_company: company, run_goal: goal, run_ceo: ceo, seed_result: seed_result} do
      {:ok, planning} =
        Issues.create_issue(%{
          title: "Mission Planning",
          status: :todo,
          priority: "high",
          company_id: company.id,
          goal_id: goal.id,
          assignee_id: ceo.id,
          assigned_role: "ceo",
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      goal_run =
        Cympho.GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})

      {:ok, checked_out} = Issues.checkout_issue(planning, ceo, :ceo)
      MockAdapter.script(ceo.id, planning.id, [%{result: seed_result}])

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, ceo.id)
        ref = Process.monitor(pid)

        try do
          assert :ok = wait_until_stopped(pid)
        after
          if Process.alive?(pid), do: Process.exit(pid, :kill)
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
        end
      end

      assert {:ok, _run} = wait_for_latest_run_status(planning.id, "completed")
      assert Repo.get!(Agent, ceo.id).no_progress_failure_count == 0

      parked = Issues.get_issue!(planning.id)
      assert parked.status == :blocked
      assert parked.monitor_state["decomposition_parked"] == true

      goal_run = Repo.get!(Cympho.GoalRuns.GoalRun, goal_run.id)
      assert goal_run.cycle_count == 1
      assert goal_run.zero_progress_cycles == 0
    end

    test "an empty run seed gives one retry instruction and still counts one failed turn",
         %{run_company: company, run_goal: goal, run_ceo: ceo, seed_result: seed_result} do
      Cympho.GoalRunsFixtures.goal_task!(company, goal, %{title: "Launch the referral program"})

      planning =
        Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Mission Planning",
          priority: "high",
          assigned_role: "ceo",
          assignee_id: ceo.id,
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      run = Cympho.GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})
      {:ok, checked_out} = Issues.checkout_issue(planning, ceo, :ceo)
      MockAdapter.script(ceo.id, planning.id, [%{result: seed_result}])

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, ceo.id)
        ref = Process.monitor(pid)

        try do
          assert :ok = wait_until_stopped(pid)
        after
          if Process.alive?(pid), do: Process.exit(pid, :kill)
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
        end
      end

      assert {:ok, turn} = wait_for_latest_run_status(planning.id, "failed")
      assert turn.log_excerpt == ":unresolved_current_issue"
      assert Repo.get!(Agent, ceo.id).no_progress_failure_count == 1

      assert %{cycle_count: 0, zero_progress_cycles: 1} =
               Repo.get!(Cympho.GoalRuns.GoalRun, run.id)

      latest = Issues.get_issue!(planning.id)
      assert latest.status == :todo
      assert latest.assignee_id == ceo.id
      refute latest.monitor_state["decomposition_parked"]

      notes = for c <- Comments.list_comments(planning.id), c.author_type == "system", do: c.body

      advice =
        "Nothing new was seeded: every initiative already exists under this goal. Propose new work, or complete the goal."

      assert Enum.count(notes, &(&1 == advice)) == 1

      refute Enum.any?(
               notes,
               &String.starts_with?(&1, "Agent actions did not resolve the current issue.")
             )

      refute Enum.any?(
               notes,
               &String.contains?(&1, "handoff, block_issue, submit_review, approve_issue")
             )
    end

    test "a comment-only planning turn names the two planning exits",
         %{run_company: company, run_goal: goal, run_ceo: ceo} do
      planning =
        Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Mission Planning",
          assigned_role: "ceo",
          assignee_id: ceo.id,
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      Cympho.GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})
      {:ok, checked_out} = Issues.checkout_issue(planning, ceo, :ceo)

      text =
        "```cympho-actions\n" <>
          Jason.encode!(%{
            "actions" => [
              %{"type" => "comment", "body" => "[owner_update] I read the seeded tasks."}
            ]
          }) <> "\n```"

      MockAdapter.script(ceo.id, planning.id, [%{result: %{"result" => text}}])

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, ceo.id)
        ref = Process.monitor(pid)

        try do
          assert :ok = wait_until_stopped(pid)
        after
          if Process.alive?(pid), do: Process.exit(pid, :kill)
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
        end
      end

      assert {:ok, turn} = wait_for_latest_run_status(planning.id, "failed")
      assert turn.log_excerpt == ":unresolved_current_issue"

      notes =
        for c <- Comments.list_comments(planning.id),
            c.author_type == "system",
            String.starts_with?(c.body, "Agent actions did not resolve"),
            do: c.body

      assert notes == [
               "Agent actions did not resolve the current issue. End the turn with `seed_mission_issues` or `complete_goal`. Assignment is kept so you can self-correct on the next turn."
             ]
    end

    test "a comment-only ordinary goal turn keeps the regular exit instruction",
         %{run_company: company, run_goal: goal, run_ceo: ceo} do
      planning =
        Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Mission Planning",
          assigned_role: "ceo",
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      Cympho.GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})

      ordinary =
        Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Ordinary goal task",
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      {:ok, checked_out} = Issues.checkout_issue(ordinary, ceo, :ceo)

      text =
        "```cympho-actions\n" <>
          Jason.encode!(%{
            "actions" => [
              %{"type" => "comment", "body" => "[owner_update] I read the seeded tasks."}
            ]
          }) <> "\n```"

      MockAdapter.script(ceo.id, ordinary.id, [%{result: %{"result" => text}}])

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, ceo.id)

        try do
          assert :ok = wait_until_stopped(pid)
        after
          if Process.alive?(pid), do: Process.exit(pid, :kill)
        end
      end

      assert {:ok, turn} = wait_for_latest_run_status(ordinary.id, "failed")
      assert turn.log_excerpt == ":unresolved_current_issue"

      notes =
        for c <- Comments.list_comments(ordinary.id),
            c.author_type == "system",
            String.starts_with?(c.body, "Agent actions did not resolve"),
            do: c.body

      assert notes == [
               "Agent actions did not resolve the current issue. Emit a resolving action: handoff, block_issue, submit_review, approve_issue, or swarm_worker_complete. Assignment is kept so you can self-correct on the next turn."
             ]
    end

    test "the same seed in a company with no run stays unresolved, as today",
         %{run_company: company, run_goal: goal, run_ceo: ceo, seed_result: seed_result} do
      {:ok, planning} = Cympho.Orchestrator.BacklogPlanner.ensure_planning_issue(company.id, ceo)
      {:ok, checked_out} = Issues.checkout_issue(planning, ceo, :ceo)
      MockAdapter.script(ceo.id, planning.id, [%{result: seed_result}])

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, ceo.id)
        ref = Process.monitor(pid)

        try do
          assert :ok = wait_until_stopped(pid)
        after
          if Process.alive?(pid), do: Process.exit(pid, :kill)
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
        end
      end

      assert {:ok, _run} = wait_for_latest_run_status(planning.id, "failed")
      assert Repo.get!(Agent, ceo.id).no_progress_failure_count == 1

      assert Repo.exists?(
               from i in Cympho.Issues.Issue,
                 where: i.goal_id == ^goal.id and i.title == "Launch the referral program"
             )

      assert Enum.any?(Comments.list_comments(planning.id), fn comment ->
               comment.author_type == "system" and
                 String.starts_with?(
                   comment.body,
                   "Agent actions did not resolve the current issue."
                 )
             end)

      reloaded = Issues.get_issue!(planning.id)
      refute reloaded.status == :blocked
      assert reloaded.assignee_id == ceo.id
      refute Map.has_key?(reloaded.monitor_state || %{}, "decomposition_parked")
    end
  end

  describe "complete_goal batch rollback and commit" do
    setup do
      %{company: company, goal: goal, ceo: ceo, seed_issues: seed_issues} =
        Cympho.GoalRunsFixtures.mission_company!()

      for issue <- seed_issues do
        {:ok, _} = Issues.transition_issue(issue, :cancelled)
      end

      {:ok, planning} =
        Issues.create_issue(%{
          title: "Mission Planning",
          status: :todo,
          priority: "high",
          company_id: company.id,
          goal_id: goal.id,
          assignee_id: ceo.id,
          assigned_role: "ceo",
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      run = Cympho.GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})
      {:ok, planning} = Issues.checkout_issue(planning, ceo, :ceo)

      done =
        Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Ship pricing page",
          status: :in_progress
        })

      {:ok, done} = Issues.transition_issue(done, :done)

      %{company: company, goal: goal, ceo: ceo, run: run, planning: planning, done: done}
    end

    test "a failing trailing comment rolls back complete_goal without leaking callbacks into the next batch",
         %{company: company, goal: goal, ceo: ceo, run: run, planning: planning, done: done} do
      run_id = run.id
      :ok = Cympho.GoalRuns.subscribe(company.id)

      # Direct execution preserves the non-binary body until the comment runs,
      # after complete_goal. The fallback passes "" to Comments.create_comment/1,
      # which rejects the required body; a literal "" would instead be a no-op.
      assert {:error, %Ecto.Changeset{}} =
               Cympho.AgentActions.execute(planning, ceo, [
                 %{
                   "type" => "complete_goal",
                   "goal_id" => goal.id,
                   "evidence" => "#{done.identifier} is live."
                 },
                 %{"type" => "comment", "body" => []}
               ])

      assert {:ok, %{status: "active"}} = Cympho.Goals.get_company_goal(company.id, goal.id)

      assert %Cympho.GoalRuns.GoalRun{status: :running, stop_reason: nil, summary: nil} =
               Repo.get!(Cympho.GoalRuns.GoalRun, run_id)

      assert Issues.get_issue!(planning.id).status == :in_progress

      refute Repo.exists?(
               from e in Cympho.AuditTrail.AuditEvent,
                 where: e.company_id == ^company.id and e.event_type == "goal_run_ended"
             )

      refute_receive {:goal_run_changed, ^run_id}

      # Nothing of the rolled-back batch may wait in this process for a later flush.
      assert Cympho.HeartbeatEngine.deferred_terminal_effects_snapshot()
             |> Map.values()
             |> Enum.all?(&(&1 == []))

      # A subsequent valid batch must commit without replaying rolled-back finish callbacks.
      assert {:ok, %{results: [%{type: "comment"}]}} =
               Cympho.AgentActions.execute(planning, ceo, [
                 %{
                   "type" => "comment",
                   "body" => "[owner_update] Retrying closure after the rejected trailing action."
                 }
               ])

      assert %Cympho.GoalRuns.GoalRun{status: :running, stop_reason: nil} =
               Repo.get!(Cympho.GoalRuns.GoalRun, run_id)

      refute Repo.exists?(
               from e in Cympho.AuditTrail.AuditEvent,
                 where: e.company_id == ^company.id and e.event_type == "goal_run_ended"
             )

      refute_receive {:goal_run_changed, ^run_id}

      # Now complete_goal with a valid comment commits cleanly.
      assert {:ok,
              %{
                issue: returned_issue,
                results: [%{type: "comment"}, %{type: "complete_goal"}]
              }} =
               Cympho.AgentActions.execute(planning, ceo, [
                 %{"type" => "comment", "body" => "[owner_update] Goal met cleanly."},
                 %{
                   "type" => "complete_goal",
                   "goal_id" => goal.id,
                   "evidence" => "#{done.identifier} is live."
                 }
               ])

      assert returned_issue.id == planning.id
      assert returned_issue.status == :done
      assert is_nil(returned_issue.assignee_id)
      assert {:ok, %{status: "completed"}} = Cympho.Goals.get_company_goal(company.id, goal.id)

      assert %Cympho.GoalRuns.GoalRun{status: :ended, stop_reason: :goal_met} =
               Repo.get!(Cympho.GoalRuns.GoalRun, run_id)

      assert Issues.get_issue!(planning.id).status == :done

      assert Repo.exists?(
               from e in Cympho.AuditTrail.AuditEvent,
                 where:
                   e.company_id == ^company.id and e.event_type == "goal_run_ended" and
                     e.actor_type == "agent" and e.actor_id == ^ceo.id
             )

      assert_receive {:goal_run_changed, ^run_id}, 5_000
    end
  end

  describe "over-budget prompt" do
    test "blocks the task once instead of releasing it every poll", %{
      agent: agent,
      agent_id: agent_id,
      issue: issue
    } do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      assert {:ok, %Agent{status: :running}} =
               Agents.update_agent_status(agent, %{status: :running})

      assert Repo.get!(Agent, agent_id).status == :running
      prior_ids = MapSet.new(Comments.list_comments(issue.id), & &1.id)
      assert Cympho.HeartbeatEngine.list_runs_for_issue(issue.id) == []

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
      ]) do
        assert :ok = with_budget_controller(checked_out, agent_id, &wait_until_stopped/1)
      end

      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.status == :blocked
      assert is_nil(reloaded.assignee_id)
      assert is_nil(reloaded.checkout_run_id)
      assert is_nil(reloaded.checked_out_at)
      refute Cympho.Orchestrator.Dispatcher.runnable_candidate?(reloaded)

      new_comments =
        Enum.reject(Comments.list_comments(issue.id), &MapSet.member?(prior_ids, &1.id))

      assert [%{author_type: "system"} = comment] = new_comments
      assert comment.body =~ "Runtime start aborted: Protected prompt content"
      assert comment.body =~ "Task blocked"

      assert comment.body =~
               "its latest review feedback, or raise the input budget, then move it back to todo."

      assert [%Run{status: "failed"} = run] = Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)
      assert run.log_excerpt =~ "prompt_input_budget_exceeded"
      assert Repo.get!(Agent, agent_id).status == :idle
    end

    test "cancels pending resume wakes on an over-budget goal task for both no-run and running-run goals",
         %{company: company, agent_id: agent_id, issue: other_issue} do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      {:ok, goal} = Cympho.Goals.create_goal(%{title: "Budget goal", company_id: company.id})

      {:ok, other_agent} =
        Agents.create_agent(%{name: "Budget peer", role: "engineer", company_id: company.id})

      unrelated = budget_wake!(agent_id, other_issue.id, "issue_children_completed")

      for run? <- [false, true] do
        if run?, do: Cympho.GoalRunsFixtures.goal_run!(company, goal)

        task =
          Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
            assignee_id: agent_id,
            assigned_role: "engineer"
          })

        resume_wakes =
          for reason <- ~w(escalation_from_subordinate issue_children_completed) do
            budget_wake!(agent_id, task.id, reason)
          end

        claimed =
          other_agent.id
          |> budget_wake!(task.id, "manual_dispatch")
          |> Wakes.AgentWake.changeset(%{
            status: "running",
            attempt_count: 1,
            claim_token: Ecto.UUID.generate(),
            claimed_at: DateTime.utc_now()
          })
          |> Repo.update!()

        assert claimed.claim_token && claimed.claimed_at
        {:ok, checked_out} = Issues.checkout_issue(task, agent_id)

        with_mocks([
          {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
        ]) do
          assert :ok = with_budget_controller(checked_out, agent_id, &wait_until_stopped/1)
        end

        reloaded = Issues.get_issue!(task.id)
        assert reloaded.status == :blocked
        assert is_nil(reloaded.assignee_id)

        for wake <- resume_wakes do
          assert Wakes.get_agent_wake!(wake.id).status == "cancelled"
        end

        assert %{status: "cancelled", claim_token: nil, claimed_at: nil} =
                 Wakes.get_agent_wake!(claimed.id)

        assert Wakes.get_agent_wake!(unrelated.id).status == "pending"
        refute Cympho.Orchestrator.Dispatcher.runnable_candidate?(reloaded)
      end
    end

    test "an owner cancellation before the budget block keeps the task cancelled and its wake untouched",
         %{agent: agent, issue: issue} do
      final = owner_change_before_budget_block(agent, issue, %{status: :cancelled})

      assert final.status == :cancelled
      assert final.assignee_id == agent.id
    end

    test "an owner unassignment before the budget block is left alone", %{
      agent: agent,
      issue: issue
    } do
      final = owner_change_before_budget_block(agent, issue, %{assignee_id: nil})

      assert final.status == :todo
      assert is_nil(final.assignee_id)
    end

    test "an owner block before the budget block keeps the owner's row", %{
      agent: agent,
      issue: issue
    } do
      final = owner_change_before_budget_block(agent, issue, %{status: :blocked})

      assert final.status == :blocked
      assert final.assignee_id == agent.id
    end
  end

  describe "goal tasks during a running run" do
    setup %{company: company} do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      {:ok, goal} = Cympho.Goals.create_goal(%{title: "Hands-off goal", company_id: company.id})
      %{goal: goal}
    end

    test "a provider breaker pause keeps the agent's queue and wakes", %{
      company: company,
      goal: goal,
      agent_id: agent_id,
      issue: issue
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      queue = for g <- [goal, nil], do: goal_run_queue!(company, g, agent_id)

      MockAdapter.script(agent_id, issue.id, [
        %{error: {:provider_failure, :rate_limited, "HTTP 429 Too Many Requests"}}
      ])

      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)
      goal_run_mock_session!(checked_out, agent_id)

      agent = Repo.get!(Agent, agent_id)
      assert agent.status == :paused
      assert Cympho.GoalRuns.breaker_pause_kind(agent) == :provider
      assert is_nil(agent.paused_by_user_id)

      # The failed task is outside the goal, so it is blocked as today.
      assert Issues.get_issue!(issue.id).status == :blocked

      for {queued, wake} <- queue do
        assert %{status: :todo, assignee_id: ^agent_id} = Issues.get_issue!(queued.id)
        assert Wakes.get_agent_wake!(wake.id).status == "pending"
      end

      assert agent.pause_reason ==
               "Provider circuit breaker paused this agent after provider rate limiting. " <>
                 "The hands-off run resumes this agent automatically; check credentials, " <>
                 "quota or a backup runtime if it keeps happening."

      assert Enum.any?(Comments.list_comments(issue.id), fn c ->
               c.author_type == "system" and
                 c.body =~ "kept its queue and wakes for the hands-off run" and
                 c.body =~ agent.pause_reason
             end)
    end

    test "a no-progress breaker pause keeps the agent's queue and wakes", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id,
      issue: issue
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      queue = for g <- [goal, nil], do: goal_run_queue!(company, g, agent_id)

      assert %{no_progress_failure_count: 2} =
               agent |> Ecto.Changeset.change(no_progress_failure_count: 2) |> Repo.update!()

      {:ok, issue} = Issues.update_issue(issue, %{status: :in_progress, assignee_id: agent_id})

      # Another agent's wake on the same task: the cleanup must leave it alone.
      {:ok, other} =
        Agents.create_agent(%{
          name: "Other engineer",
          role: "engineer",
          company_id: company.id,
          adapter: :claude_code,
          adapter_type: "claude_code"
        })

      {:ok, other_wake} =
        Wakes.do_wake_agent(other.id, issue.id, "manual_dispatch", "system", nil, %{
          "source" => "goal-run-test"
        })

      comment_only = %{
        "content" => [
          %{
            "type" => "text",
            "text" => """
            I left a note and will keep going.

            ```cympho-actions
            {"actions":[{"type":"comment","body":"Still working; no resolving action yet."}]}
            ```
            """
          }
        ]
      }

      MockAdapter.script(agent_id, issue.id, [%{result: comment_only}])
      goal_run_mock_session!(issue, agent_id)

      reloaded_agent = Repo.get!(Agent, agent_id)
      assert reloaded_agent.status == :paused
      assert Cympho.GoalRuns.breaker_pause_kind(reloaded_agent) == :breaker
      assert reloaded_agent.pause_reason =~ "No-progress circuit breaker paused this agent"
      assert reloaded_agent.no_progress_failure_count == 0

      failed = Issues.get_issue!(issue.id)
      assert failed.status == :blocked
      assert is_nil(failed.assignee_id)
      assert failed.monitor_state["blocker_packet"]["kind"] == "other"

      # The parked task keeps no waiting wake of the paused agent.
      refute Enum.any?(Wakes.list_issue_wakes(issue.id), fn w ->
               w.agent_id == agent_id and w.status in ["pending", "running"]
             end)

      assert Wakes.get_agent_wake!(other_wake.id).status == "pending"

      for {queued, wake} <- queue do
        assert %{status: :todo, assignee_id: ^agent_id} = Issues.get_issue!(queued.id)
        assert Wakes.get_agent_wake!(wake.id).status == "pending"
      end

      assert Enum.any?(Comments.list_comments(issue.id), fn c ->
               c.author_type == "system" and c.body =~ "3 consecutive no-progress turns" and
                 c.body =~ "kept its queue and wakes for the hands-off run"
             end)
    end

    test "an adapter breaker pause keeps the agent's queue and wakes", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id,
      issue: issue
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      queue = for g <- [goal, nil], do: goal_run_queue!(company, g, agent_id)

      assert %{adapter_failure_count: 2} =
               agent |> Ecto.Changeset.change(adapter_failure_count: 2) |> Repo.update!()

      goal_run_adapter_breaker!(issue, agent_id)

      reloaded_agent = Repo.get!(Agent, agent_id)
      assert reloaded_agent.status == :paused
      assert Cympho.GoalRuns.breaker_pause_kind(reloaded_agent) == :breaker
      assert reloaded_agent.pause_reason =~ "Adapter circuit breaker paused this agent"
      assert reloaded_agent.adapter_failure_count == 0

      for {queued, wake} <- queue do
        assert %{status: :todo, assignee_id: ^agent_id} = Issues.get_issue!(queued.id)
        assert Wakes.get_agent_wake!(wake.id).status == "pending"
      end
    end

    test(
      "outside a running run, an adapter breaker pause still rehomes the queue and cancels wakes",
      %{
        company: company,
        goal: goal,
        agent: agent,
        agent_id: agent_id,
        issue: issue
      }
    ) do
      # Neither a paused run of this company nor another company's running run keeps the queue.
      _paused = Cympho.GoalRunsFixtures.goal_run!(company, goal, %{status: :paused})
      %{company: other, goal: other_goal} = Cympho.GoalRunsFixtures.mission_company!()
      _elsewhere = Cympho.GoalRunsFixtures.goal_run!(other, other_goal)

      {queued, wake} = goal_run_queue!(company, goal, agent_id)

      assert %{adapter_failure_count: 2} =
               agent |> Ecto.Changeset.change(adapter_failure_count: 2) |> Repo.update!()

      goal_run_adapter_breaker!(issue, agent_id)

      reloaded_agent = Repo.get!(Agent, agent_id)
      assert reloaded_agent.status == :paused
      assert reloaded_agent.pause_reason =~ "Adapter circuit breaker paused this agent"
      assert Issues.get_issue!(queued.id).assignee_id == nil
      assert Wakes.get_agent_wake!(wake.id).status == "cancelled"
    end

    test "a provider limit on a goal task releases it to todo with its assignee", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)
      reason = {:provider_failure, :rate_limited, "HTTP 429 Too Many Requests"}
      bound = goal_run_provider_session!(task, agent_id, reason)

      reloaded = Issues.get_issue!(task.id)
      assert reloaded.status == :todo
      assert reloaded.assignee_id == agent_id
      assert is_nil(reloaded.checkout_run_id)
      assert is_nil(reloaded.checked_out_at)
      assert reloaded.lock_version == bound.lock_version + 1
      assert_goal_run_provider_queues(queues, agent_id, "pending")
      assert_goal_run_provider_pause(task.id, agent_id, reason, "provider rate limiting")
    end

    test "a provider limit on a budget-stopped agent leaves the stop and posts no breaker comment",
         %{company: company, goal: goal, agent_id: agent_id} do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      {task, _queues} = goal_run_provider_case!(company, goal, agent_id)
      reason = {:provider_failure, :rate_limited, "HTTP 429 Too Many Requests"}

      budget_stop =
        "Budget hard stop 00000000-0000-0000-0000-000000000001: agent spend 101.00 USD " <>
          "exceeded 100.00 USD. Raise or resolve the budget before resuming."

      # The turn's bill crossed the agent's hard limit just before its provider failure.
      goal_run_provider_session!(task, agent_id, reason, fn bound ->
        assert {:ok, _stopped} = Agents.pause_agent(agent_id, budget_stop, rehome?: false)
        bound
      end)

      agent = Repo.get!(Agent, agent_id)
      assert agent.status == :paused
      assert agent.pause_reason == budget_stop
      assert Cympho.GoalRuns.breaker_pause_kind(agent) == nil

      refute Enum.any?(Comments.list_comments(task.id), fn c ->
               c.author_type == "system" and c.body =~ "Provider circuit breaker"
             end)
    end

    test "a provider outage on a goal task releases it and pauses the agent with the provider reason",
         %{company: company, goal: goal, agent_id: agent_id} do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)
      reason = {:http_error, 503, "service unavailable"}
      goal_run_provider_session!(task, agent_id, reason)

      reloaded = Issues.get_issue!(task.id)
      assert reloaded.status == :todo
      assert reloaded.assignee_id == agent_id
      assert is_nil(reloaded.checkout_run_id)
      assert is_nil(reloaded.checked_out_at)
      assert_goal_run_provider_queues(queues, agent_id, "pending")
      assert_goal_run_provider_pause(task.id, agent_id, reason, "a provider outage")
    end

    test "when the run is paused, a provider limit on a goal task blocks it and rehomes the queue",
         %{company: company, goal: goal, agent_id: agent_id} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      attrs = %{status: :paused, paused_at: now}
      _paused = Cympho.GoalRunsFixtures.goal_run!(company, goal, attrs)
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)
      reason = {:provider_failure, :rate_limited, "HTTP 429 Too Many Requests"}
      goal_run_provider_session!(task, agent_id, reason)

      assert Issues.get_issue!(task.id).status == :blocked
      assert Repo.get!(Agent, agent_id).status == :paused
      assert_goal_run_provider_queues(queues, nil, "cancelled")
    end

    test "with no run, a provider limit on a goal task blocks it and rehomes the queue, as today",
         %{company: company, goal: goal, agent_id: agent_id} do
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)
      reason = {:provider_failure, :rate_limited, "HTTP 429 Too Many Requests"}
      goal_run_provider_session!(task, agent_id, reason)

      assert Issues.get_issue!(task.id).status == :blocked
      assert Repo.get!(Agent, agent_id).status == :paused
      assert_goal_run_provider_queues(queues, nil, "cancelled")
    end

    test "quota exhaustion on a running goal retains its task and queue", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)
      reason = {:provider_failure, :quota_exceeded, "insufficient_quota"}
      goal_run_provider_session!(task, agent_id, reason)

      reloaded = Issues.get_issue!(task.id)
      assert reloaded.status == :todo
      assert reloaded.assignee_id == agent_id
      assert_goal_run_provider_queues(queues, agent_id, "pending")
      assert_goal_run_provider_pause(task.id, agent_id, reason, "quota exhaustion")
    end

    test "quota exhaustion without a run blocks the task and rehomes its queue", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)
      reason = {:provider_failure, :quota_exceeded, "insufficient_quota"}
      goal_run_provider_session!(task, agent_id, reason)

      assert Issues.get_issue!(task.id).status == :blocked
      assert Repo.get!(Agent, agent_id).status == :paused
      assert_goal_run_provider_queues(queues, nil, "cancelled")
    end

    test "an outage on a paused goal blocks the task and idles the agent", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      attrs = %{status: :paused, paused_at: now}
      _paused = Cympho.GoalRunsFixtures.goal_run!(company, goal, attrs)
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)
      goal_run_provider_session!(task, agent_id, {:http_error, 503, "service unavailable"})

      assert Issues.get_issue!(task.id).status == :blocked
      assert Repo.get!(Agent, agent_id).status == :idle
      assert_goal_run_provider_queues(queues, agent_id, "pending")
    end

    test "a non-provider failure on a running goal blocks the task and idles the agent", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)
      goal_run_provider_session!(task, agent_id, {:http_error, 403, "forbidden"})

      assert Issues.get_issue!(task.id).status == :blocked
      assert Repo.get!(Agent, agent_id).status == :idle
      assert_goal_run_provider_queues(queues, agent_id, "pending")
    end

    test "provider wait releases a still-bound checkout when the heartbeat clear is refused", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      {task, _queues} = goal_run_provider_case!(company, goal, agent_id)
      task_id = task.id
      observer = self()
      reason = {:http_error, 503, "service unavailable"}

      with_mock Issues, [:passthrough],
        clear_checkout_lock_for_run: fn
          ^task_id, ^agent_id, run_id, :todo when is_binary(run_id) ->
            send(observer, {:heartbeat_clear_refused, run_id})
            {:error, :checkout_not_owned}

          id, agent, run, status ->
            :meck.passthrough([id, agent, run, status])
        end do
        bound = goal_run_provider_session!(task, agent_id, reason)
        run_id = bound.checkout_run_id
        assert_received {:heartbeat_clear_refused, ^run_id}
        # The release is the compare-and-set, never a plain update (D8).
        assert called(Issues.clear_checkout_lock(:_, :todo))

        reloaded = Issues.get_issue!(task.id)
        assert reloaded.status == :todo
        assert reloaded.assignee_id == agent_id
        assert is_nil(reloaded.checkout_run_id)
        assert is_nil(reloaded.checked_out_at)
        assert_goal_run_provider_pause(task.id, agent_id, reason, "a provider outage")
      end
    end

    test "a late provider error leaves a fresh unbound checkout of the same agent alone", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      {task, _queues} = goal_run_provider_case!(company, goal, agent_id)
      reason = {:http_error, 529, "overloaded"}

      successor =
        goal_run_provider_session!(task, agent_id, reason, fn bound ->
          {:ok, released} =
            Issues.clear_checkout_lock_for_run(task.id, agent_id, bound.checkout_run_id, :todo)

          {:ok, next} = Issues.checkout_issue(released, agent_id)
          assert next.status == :in_progress
          assert next.assignee_id == agent_id
          assert is_nil(next.checkout_run_id)
          assert %DateTime{} = next.checked_out_at
          next
        end)

      reloaded = Issues.get_issue!(task.id)
      assert reloaded.status == :in_progress
      assert reloaded.assignee_id == agent_id
      assert is_nil(reloaded.checkout_run_id)
      assert reloaded.checked_out_at == successor.checked_out_at
      assert reloaded.lock_version == successor.lock_version
      assert_goal_run_provider_pause(task.id, agent_id, reason, "a provider outage")
    end

    test "a late provider error leaves a blocked unassigned task alone", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      {task, _queues} = goal_run_provider_case!(company, goal, agent_id)
      reason = {:provider_failure, :provider_unavailable, "overloaded"}

      blocked =
        goal_run_provider_session!(task, agent_id, reason, fn bound ->
          {:ok, row} =
            Issues.update_issue(bound, %{
              status: :blocked,
              assignee_id: nil,
              checkout_run_id: nil,
              checked_out_at: nil
            })

          assert row.status == :blocked
          assert is_nil(row.assignee_id)
          row
        end)

      reloaded = Issues.get_issue!(task.id)
      assert reloaded.status == :blocked
      assert is_nil(reloaded.assignee_id)
      assert is_nil(reloaded.checkout_run_id)
      assert is_nil(reloaded.checked_out_at)
      assert reloaded.lock_version == blocked.lock_version
      assert_goal_run_provider_pause(task.id, agent_id, reason, "a provider outage")
    end

    test "an outage after the task moves to another goal takes the ordinary path", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      {:ok, other} = Cympho.Goals.create_goal(%{company_id: company.id, title: "Other goal"})
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)
      reason = {:http_error, 503, "service unavailable"}

      goal_run_provider_session!(task, agent_id, reason, fn bound ->
        assert bound.goal_id == goal.id
        {:ok, moved} = Issues.update_issue(bound, %{goal_id: other.id})
        assert moved.goal_id == other.id
        assert moved.assignee_id == agent_id
        assert moved.checkout_run_id == bound.checkout_run_id
        assert moved.checked_out_at == bound.checked_out_at
        assert moved.status == :in_progress
      end)

      reloaded = Issues.get_issue!(task.id)
      assert reloaded.goal_id == other.id
      assert reloaded.status == :blocked
      assert Repo.get!(Agent, agent_id).status == :idle
      assert_goal_run_provider_queues(queues, agent_id, "pending")
    end

    test "a late provider error leaves a task given to another agent alone", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)

      {:ok, other} =
        Agents.create_agent(%{name: "Other engineer", role: "engineer", company_id: company.id})

      reason = {:http_error, 503, "service unavailable"}

      moved =
        goal_run_provider_session!(task, agent_id, reason, fn bound ->
          {:ok, row} = Issues.update_issue(bound, %{assignee_id: other.id})
          assert row.assignee_id == other.id
          row
        end)

      reloaded = Issues.get_issue!(task.id)
      assert reloaded.status == :in_progress
      assert reloaded.assignee_id == other.id
      assert reloaded.lock_version == moved.lock_version
      assert_goal_run_provider_queues(queues, agent_id, "pending")
      assert_goal_run_provider_pause(task.id, agent_id, reason, "a provider outage")
    end

    test "a late non-provider failure leaves a task given to another agent alone", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)

      {:ok, other} =
        Agents.create_agent(%{name: "Other engineer", role: "engineer", company_id: company.id})

      moved =
        goal_run_provider_session!(task, agent_id, {:http_error, 403, "forbidden"}, fn bound ->
          {:ok, row} = Issues.update_issue(bound, %{assignee_id: other.id})
          assert row.assignee_id == other.id
          row
        end)

      reloaded = Issues.get_issue!(task.id)
      assert reloaded.status == :in_progress
      assert reloaded.assignee_id == other.id
      assert reloaded.lock_version == moved.lock_version
      assert Repo.get!(Agent, agent_id).status == :idle
      assert_goal_run_provider_queues(queues, agent_id, "pending")
    end

    test "a billed first result_error records cost through HeartbeatEngine and stays todo for retry",
         %{agent_id: agent_id, issue: issue} do
      session_id = "session-billed-result-error"
      {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

      usage = %{
        "usage" => %{"input_tokens" => 1000, "output_tokens" => 200},
        "total_cost_usd" => 0.12
      }

      with_mocks([
        {Cympho.Adapters, [],
         [resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end]},
        {Cympho.AgentRunner, [],
         [
           run: fn _issue, _agent_id, recipient_pid, opts ->
             registered_session(session_id, recipient_pid, opts)
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)

        try do
          assert wait_for_session_id(pid, session_id)

          send(
            pid,
            {:turn_ended_with_error, session_id, {:result_error, "error_max_turns"}, usage}
          )

          assert :ok = finish_synthetic_worker(session_id)
          assert :ok = wait_until_stopped(pid)
        after
          send(pid, {:stop_orchestrator, :shutdown})
          _ = Cympho.AdapterSessions.cancel_and_wait(session_id, :shutdown, 2_000)
          assert :ok = wait_until_stopped(pid)
          assert :ok = Cympho.AdapterSessions.wait_for_exit(session_id, 2_000)
        end
      end

      run = Repo.get_by!(Run, issue_id: checked_out.id)
      assert run.status == "failed"
      assert run.input_tokens == 1000
      assert run.output_tokens == 200
      assert run.cost_usd && Decimal.eq?(run.cost_usd, Decimal.new("0.12"))

      ledger = Repo.get_by!(Cympho.Finances.TokenUsage, heartbeat_run_id: run.id)
      assert ledger.input_tokens == 1000
      assert ledger.output_tokens == 200
      assert Decimal.eq?(ledger.cost_usd, Decimal.new("0.12"))

      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.status == :todo
      assert reloaded.assignee_id == agent_id
      assert is_nil(reloaded.checkout_run_id)

      reloaded_agent = Repo.get!(Agent, agent_id)
      assert reloaded_agent.status == :idle
      assert reloaded_agent.no_progress_failure_count == 1

      comments = Comments.list_comments(issue.id)
      assert Enum.any?(comments, &(&1.body =~ "error_max_turns"))
      refute Enum.any?(comments, &(&1.body =~ "before Cympho could classify"))
    end

    test "three consecutive result_errors during a running run trip the breaker and keep the queue",
         %{company: company, goal: goal, agent_id: agent_id} do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)

      task =
        Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
          assignee_id: agent_id,
          assigned_role: "engineer"
        })

      {queued, wake} = goal_run_queue!(company, goal, agent_id)

      for {strike, reason} <- [
            {1, {:result_error, nil}},
            {2, {:result_error, "error_max_turns"}}
          ] do
        current = Issues.get_issue!(task.id)
        MockAdapter.script(agent_id, task.id, [%{error: reason}])
        {:ok, checked_out} = Issues.checkout_issue(current, agent_id)
        goal_run_mock_session!(checked_out, agent_id)

        after_strike = Issues.get_issue!(task.id)
        assert after_strike.status == :todo
        assert after_strike.assignee_id == agent_id

        reloaded_agent = Repo.get!(Agent, agent_id)
        assert reloaded_agent.status == :idle
        assert reloaded_agent.no_progress_failure_count == strike
      end

      current = Issues.get_issue!(task.id)
      MockAdapter.script(agent_id, task.id, [%{error: {:result_error, "error_max_turns"}}])
      {:ok, checked_out} = Issues.checkout_issue(current, agent_id)
      goal_run_mock_session!(checked_out, agent_id)

      parked = Issues.get_issue!(task.id)
      assert parked.status == :blocked
      assert is_nil(parked.assignee_id)
      packet = parked.monitor_state["blocker_packet"]
      assert packet["schema"] == "cympho.blocker_packet.v1"
      assert packet["reason"] =~ "3 consecutive no-progress turns"
      assert packet["reason"] =~ "error_max_turns"

      assert packet["attempted_fix"] ==
               "See the turn output or the adapter error comment for the latest failed turn."

      paused_agent = Repo.get!(Agent, agent_id)
      assert paused_agent.status == :paused
      assert paused_agent.no_progress_failure_count == 0
      assert paused_agent.pause_reason =~ "No-progress circuit breaker paused this agent"

      assert Issues.get_issue!(queued.id).assignee_id == agent_id
      assert Wakes.get_agent_wake!(wake.id).status == "pending"

      assert Enum.any?(
               Comments.list_comments(task.id),
               &(&1.body =~ "kept its queue and wakes for the hands-off run")
             )
    end

    test "without a running run, three result_errors trip the breaker and rehome the queue",
         %{company: company, goal: goal, agent_id: agent_id} do
      task =
        Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
          assignee_id: agent_id,
          assigned_role: "engineer"
        })

      {queued, wake} = goal_run_queue!(company, goal, agent_id)

      for strike <- 1..3 do
        current = Issues.get_issue!(task.id)
        MockAdapter.script(agent_id, task.id, [%{error: {:result_error, "error_max_turns"}}])
        {:ok, checked_out} = Issues.checkout_issue(current, agent_id)
        goal_run_mock_session!(checked_out, agent_id)

        if strike < 3 do
          retry = Issues.get_issue!(task.id)
          assert retry.status == :todo
          assert retry.assignee_id == agent_id
          assert is_nil(retry.checkout_run_id)
          assert Repo.get!(Agent, agent_id).status == :idle
          assert Repo.get!(Agent, agent_id).no_progress_failure_count == strike
        end
      end

      assert Issues.get_issue!(task.id).status == :blocked
      paused_agent = Repo.get!(Agent, agent_id)
      assert paused_agent.status == :paused
      assert paused_agent.pause_reason =~ "No-progress circuit breaker paused this agent"
      assert is_nil(Issues.get_issue!(queued.id).assignee_id)
      assert Wakes.get_agent_wake!(wake.id).status == "cancelled"
    end

    test "when the run is paused, three result_errors trip the breaker and rehome the queue",
         %{company: company, goal: goal, agent_id: agent_id} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      _paused =
        Cympho.GoalRunsFixtures.goal_run!(company, goal, %{status: :paused, paused_at: now})

      task =
        Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
          assignee_id: agent_id,
          assigned_role: "engineer"
        })

      {queued, wake} = goal_run_queue!(company, goal, agent_id)

      for strike <- 1..3 do
        current = Issues.get_issue!(task.id)
        MockAdapter.script(agent_id, task.id, [%{error: {:result_error, "error_max_turns"}}])
        {:ok, checked_out} = Issues.checkout_issue(current, agent_id)
        goal_run_mock_session!(checked_out, agent_id)

        if strike < 3 do
          retry = Issues.get_issue!(task.id)
          assert retry.status == :todo
          assert retry.assignee_id == agent_id
          assert is_nil(retry.checkout_run_id)
          assert Repo.get!(Agent, agent_id).status == :idle
          assert Repo.get!(Agent, agent_id).no_progress_failure_count == strike
        end
      end

      assert Issues.get_issue!(task.id).status == :blocked
      assert Repo.get!(Agent, agent_id).status == :paused
      assert is_nil(Issues.get_issue!(queued.id).assignee_id)
      assert Wakes.get_agent_wake!(wake.id).status == "cancelled"
    end

    test "a provider-text result_error on a goal task waits on the provider without adding a strike",
         %{company: company, goal: goal, agent: agent, agent_id: agent_id} do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)

      task =
        Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
          assignee_id: agent_id,
          assigned_role: "engineer"
        })

      {:ok, seeded} = Agents.update_agent(agent, %{no_progress_failure_count: 1})
      assert seeded.no_progress_failure_count == 1

      {queued, wake} = goal_run_queue!(company, goal, agent_id)
      MockAdapter.script(agent_id, task.id, [%{error: {:result_error, "rate limit exceeded"}}])
      {:ok, checked_out} = Issues.checkout_issue(task, agent_id)
      goal_run_mock_session!(checked_out, agent_id)

      failed = Repo.get_by!(Run, issue_id: task.id)
      assert failed.status == "failed"
      assert failed.run_metadata["adapter_error"]["category"] == "rate_limited"

      reloaded = Issues.get_issue!(task.id)
      assert reloaded.status == :todo
      assert reloaded.assignee_id == agent_id

      paused_agent = Repo.get!(Agent, agent_id)
      assert paused_agent.status == :paused
      assert paused_agent.no_progress_failure_count == 1
      assert paused_agent.pause_reason =~ "Provider circuit breaker paused this agent"

      assert Issues.get_issue!(queued.id).assignee_id == agent_id
      assert Wakes.get_agent_wake!(wake.id).status == "pending"
    end

    test "a late result_error leaves a task given to another agent alone and keeps the adapter streak",
         %{company: company, goal: goal, agent: agent, agent_id: agent_id} do
      {:ok, %{adapter_failure_count: 2}} = Agents.update_agent(agent, %{adapter_failure_count: 2})
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)

      {:ok, other} =
        Agents.create_agent(%{name: "Other engineer", role: "engineer", company_id: company.id})

      moved =
        goal_run_provider_session!(task, agent_id, {:result_error, "error_max_turns"}, fn bound ->
          {:ok, row} = Issues.update_issue(bound, %{assignee_id: other.id})
          assert row.assignee_id == other.id
          row
        end)

      reloaded = Issues.get_issue!(task.id)
      assert reloaded.status == :in_progress
      assert reloaded.assignee_id == other.id
      assert reloaded.lock_version == moved.lock_version

      reloaded_agent = Repo.get!(Agent, agent_id)
      assert reloaded_agent.status == :idle
      assert reloaded_agent.adapter_failure_count == 2
      assert reloaded_agent.no_progress_failure_count == 0
      assert_goal_run_provider_queues(queues, agent_id, "pending")
    end

    test "a late result_error leaves a fresh unbound checkout of the same agent alone", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)

      successor =
        goal_run_provider_session!(task, agent_id, {:result_error, "error_max_turns"}, fn bound ->
          {:ok, released} =
            Issues.clear_checkout_lock_for_run(task.id, agent_id, bound.checkout_run_id, :todo)

          {:ok, next} = Issues.checkout_issue(released, agent_id)
          assert is_nil(next.checkout_run_id)
          next
        end)

      reloaded = Issues.get_issue!(task.id)
      assert reloaded.status == :in_progress
      assert reloaded.assignee_id == agent_id
      assert reloaded.checked_out_at == successor.checked_out_at
      assert reloaded.lock_version == successor.lock_version

      reloaded_agent = Repo.get!(Agent, agent_id)
      assert reloaded_agent.status == :idle
      assert reloaded_agent.no_progress_failure_count == 0
      assert_goal_run_provider_queues(queues, agent_id, "pending")
    end

    test "a result_error releases the bound checkout once and counts one strike", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      {task, queues} = goal_run_provider_case!(company, goal, agent_id)
      bound = goal_run_provider_session!(task, agent_id, {:result_error, "error_max_turns"})

      reloaded = Issues.get_issue!(task.id)
      assert reloaded.status == :todo
      assert reloaded.assignee_id == agent_id
      assert is_nil(reloaded.checkout_run_id)
      assert reloaded.lock_version == bound.lock_version + 1

      reloaded_agent = Repo.get!(Agent, agent_id)
      assert reloaded_agent.status == :idle
      assert reloaded_agent.no_progress_failure_count == 1
      assert_goal_run_provider_queues(queues, agent_id, "pending")
    end

    test "a result_error releases a still-bound checkout when the heartbeat clear is refused", %{
      company: company,
      goal: goal,
      agent_id: agent_id
    } do
      {task, _queues} = goal_run_provider_case!(company, goal, agent_id)
      task_id = task.id

      with_mock Issues, [:passthrough],
        clear_checkout_lock_for_run: fn
          ^task_id, ^agent_id, run_id, :todo when is_binary(run_id) ->
            {:error, :checkout_not_owned}

          id, agent, run, status ->
            :meck.passthrough([id, agent, run, status])
        end do
        bound = goal_run_provider_session!(task, agent_id, {:result_error, "error_max_turns"})

        reloaded = Issues.get_issue!(task.id)
        assert reloaded.status == :todo
        assert reloaded.assignee_id == agent_id
        assert is_nil(reloaded.checkout_run_id)
        assert is_nil(reloaded.checked_out_at)
        assert reloaded.lock_version == bound.lock_version + 1
        assert Repo.get!(Agent, agent_id).no_progress_failure_count == 1
      end
    end

    for {text, category, label} <- [
          {"insufficient_quota", :quota_exceeded, "quota exhaustion"},
          {"overloaded_error", :provider_unavailable, "a provider outage"}
        ] do
      @tag provider_text: {text, category, label}
      test "a result_error saying #{text} on a goal task waits on the provider", %{
        company: company,
        goal: goal,
        agent_id: agent_id,
        provider_text: {text, category, label}
      } do
        _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
        {task, queues} = goal_run_provider_case!(company, goal, agent_id)
        _bound = goal_run_provider_session!(task, agent_id, {:result_error, text})

        failed = Repo.get_by!(Run, issue_id: task.id)
        assert failed.run_metadata["adapter_error"]["category"] == Atom.to_string(category)
        assert failed.log_excerpt == text

        reloaded = Issues.get_issue!(task.id)
        assert reloaded.status == :todo
        assert reloaded.assignee_id == agent_id
        assert Repo.get!(Agent, agent_id).no_progress_failure_count == 0
        assert_goal_run_provider_queues(queues, agent_id, "pending")
        reason = {:provider_failure, category, text}
        assert_goal_run_provider_pause(task.id, agent_id, reason, label)
      end
    end

    test "a third result_error whose pause is refused leaves the agent in error", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id
    } do
      {:ok, %{no_progress_failure_count: 2}} =
        Agents.update_agent(agent, %{no_progress_failure_count: 2})

      {task, _queues} = goal_run_provider_case!(company, goal, agent_id)

      with_mock Agents, [:passthrough],
        pause_agent: fn ^agent_id, _reason, _opts -> {:error, :refused} end do
        goal_run_provider_session!(task, agent_id, {:result_error, "error_max_turns"})
      end

      reloaded_agent = Repo.get!(Agent, agent_id)
      assert reloaded_agent.status == :error
      assert reloaded_agent.no_progress_failure_count == 3

      assert Enum.any?(
               Comments.list_comments(task.id),
               &(&1.body =~ "could not pause the agent automatically")
             )
    end

    test "a goal task with 4 failed runs in a row is blocked", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id,
      issue: sibling
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)

      task =
        Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
          assignee_id: agent_id,
          assigned_role: "engineer"
        })

      {:ok, earlier_agent} =
        Agents.create_agent(%{name: "Earlier engineer", role: "engineer", company_id: company.id})

      goal_run_failed_runs!(agent, task, ["rate_limited"])
      Cympho.GoalRunsFixtures.agent_run!(earlier_agent, task, %{status: "failed"})
      goal_run_failed_runs!(agent, task, ["no_output"])
      Cympho.GoalRunsFixtures.agent_run!(agent, sibling)

      MockAdapter.script(agent_id, task.id, [
        %{error: {:parse_error, "missing text content"}},
        %{error: :no_output}
      ])

      {:ok, checked_out} = Issues.checkout_issue(task, agent_id)
      goal_run_mock_session!(checked_out, agent_id)

      blocked = Issues.get_issue!(task.id)
      assert blocked.status == :blocked
      assert is_nil(blocked.assignee_id)
      assert is_nil(blocked.checkout_run_id)
      assert is_nil(blocked.checked_out_at)
      refute goal_run_runtime_retry?(task.id)

      comments = Comments.list_comments(task.id)

      block_comment = "Blocked after 4 failed runs in a row on this task. No retry was queued."
      assert [%{author_type: "system"}] = Enum.filter(comments, &(&1.body == block_comment))

      refute Enum.any?(comments, &(&1.body =~ "released for redispatch"))
    end

    test "a provider failure among the last 4 runs keeps the goal task released", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)

      for category <- ~w(quota_exceeded rate_limited provider_unavailable) do
        task =
          Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
            assignee_id: agent_id,
            assigned_role: "engineer"
          })

        goal_run_failed_runs!(agent, task, ["no_output", "no_output", category])
        checked_out = goal_run_parse_checkout!(task, agent_id)
        goal_run_mock_session!(checked_out, agent_id)
        goal_run_assert_released!(task.id, agent_id)
      end
    end

    test "a short history or a completed run inside the last four keeps the task released", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)

      for history <- [:short, "completed", "cancelled"] do
        task =
          Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
            assignee_id: agent_id,
            assigned_role: "engineer"
          })

        goal_run_failed_runs!(agent, task, ["no_output"])

        if history != :short do
          goal_run_failed_runs!(agent, task, ["no_output"])
          Cympho.GoalRunsFixtures.agent_run!(agent, task, %{status: history})
        end

        checked_out = goal_run_parse_checkout!(task, agent_id)
        goal_run_mock_session!(checked_out, agent_id)
        goal_run_assert_released!(task.id, agent_id)
      end
    end

    test "with no run, a goal task with 4 failed runs is released to todo, as today", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id
    } do
      checked_out = goal_run_block_checkout!(company, goal, agent)
      goal_run_mock_session!(checked_out, agent_id)
      goal_run_assert_released!(checked_out.id, agent_id)
    end

    test "four failures on an ordinary task or a paused run's task still queue a retry", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id
    } do
      run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      ordinary = goal_run_block_checkout!(company, goal, agent, %{goal_id: nil})
      goal_run_mock_session!(ordinary, agent_id)
      goal_run_assert_released!(ordinary.id, agent_id)

      run |> Ecto.Changeset.change(status: :paused) |> Repo.update!()
      paused = goal_run_block_checkout!(company, goal, agent)
      goal_run_mock_session!(paused, agent_id)
      goal_run_assert_released!(paused.id, agent_id)
    end

    test "a successor claim between the first read and blocking survives with its environment", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, project} =
        Cympho.Projects.create_project(%{
          name: "Block Race Proj #{System.unique_integer([:positive])}",
          prefix: "BLK",
          company_id: company.id
        })

      {:ok, pw} =
        Cympho.Workspaces.create_project_workspace(%{
          name: "Block Race PW #{System.unique_integer([:positive])}",
          company_id: company.id,
          project_id: project.id,
          cwd: File.cwd!(),
          default_ref: "main",
          is_primary: true,
          source_type: "local"
        })

      checked_out = goal_run_block_checkout!(company, goal, agent, %{project_id: project.id})

      {:ok, successor_handle} =
        Cympho.Workspaces.Drivers.Fake.acquire(%{company_id: company.id}, %{})

      try do
        {claim, successor_run, successor_ew} =
          goal_run_at_block_attempt!(checked_out, agent_id, fn _pid ->
            {:ok, successor_ew} =
              Cympho.Workspaces.create_execution_workspace(%{
                name: "Block Race Successor EW",
                status: "open",
                company_id: company.id,
                project_id: project.id,
                project_workspace_id: pw.id,
                source_issue_id: checked_out.id,
                provider_type: "fake",
                provider_ref: successor_handle.provider_ref
              })

            successor_run =
              Cympho.GoalRunsFixtures.agent_run!(agent, checked_out, %{
                status: "running",
                started_at: now,
                completed_at: nil
              })

            {:ok, bound} = Issues.bind_checkout_run(checked_out.id, agent_id, successor_run.id)
            {:ok, claim} = Issues.update_issue(bound, %{execution_workspace_id: successor_ew.id})
            {claim, successor_run, successor_ew}
          end)

        current = Issues.get_issue!(checked_out.id)
        assert current.status == :in_progress
        assert current.checkout_run_id == successor_run.id
        assert current.assignee_id == agent_id
        assert current.checked_out_at == claim.checked_out_at
        assert current.lock_version == claim.lock_version
        assert current.execution_workspace_id == successor_ew.id
        assert Repo.get!(Run, successor_run.id).status == "running"
        assert {:ok, _} = Cympho.Workspaces.Drivers.Fake.execute(successor_handle, "echo ok", %{})

        assert Cympho.Workspaces.get_execution_workspace!(successor_ew.id).provider_ref ==
                 successor_handle.provider_ref

        goal_run_assert_no_block_or_retry!(checked_out.id)
      after
        :ok = Cympho.Workspaces.Drivers.Fake.release(successor_handle, %{})
      end
    end

    test "the block leaves a new same-agent checkout alone before its run binds", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      checked_out = goal_run_block_checkout!(company, goal, agent)

      claim =
        goal_run_at_block_attempt!(checked_out, agent_id, fn _pid ->
          released = Issues.get_issue!(checked_out.id)
          assert released.status == :todo
          assert is_nil(released.checked_out_at)
          {:ok, claim} = Issues.checkout_issue(released, agent_id)
          assert claim.status == :in_progress
          assert %DateTime{} = claim.checked_out_at
          assert is_nil(claim.checkout_run_id)
          claim
        end)

      current = Issues.get_issue!(checked_out.id)
      assert current.status == :in_progress
      assert current.assignee_id == agent_id
      assert is_nil(current.checkout_run_id)
      assert current.checked_out_at == claim.checked_out_at
      assert current.lock_version == claim.lock_version
      goal_run_assert_no_block_or_retry!(checked_out.id)
    end

    test "the block respects an intervening block or removal of the assignee", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)

      # The positive test uses the released {:todo, agent_id}. Change each dimension
      # alone, then check the real blocked-and-unassigned shape against both neighbours.
      for {status, assignee} <- [{:blocked, agent_id}, {:todo, nil}, {:blocked, nil}] do
        checked_out = goal_run_block_checkout!(company, goal, agent)

        changed =
          goal_run_at_block_attempt!(checked_out, agent_id, fn _pid ->
            released = Issues.get_issue!(checked_out.id)
            assert {released.status, released.assignee_id} == {:todo, agent_id}
            assert is_nil(released.checkout_run_id) and is_nil(released.checked_out_at)
            attrs = %{status: status, assignee_id: assignee}
            {:ok, changed} = Issues.update_issue(released, attrs)
            changed
          end)

        current = Issues.get_issue!(checked_out.id)
        assert {current.status, current.assignee_id} == {status, assignee}
        assert is_nil(current.checkout_run_id) and is_nil(current.checked_out_at)
        assert current.lock_version == changed.lock_version
        goal_run_assert_no_block_or_retry!(checked_out.id)
      end
    end

    test "moving only the goal before the locked block takes the ordinary release", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      {:ok, other} = Cympho.Goals.create_goal(%{title: "Other goal", company_id: company.id})
      checked_out = goal_run_block_checkout!(company, goal, agent)

      goal_run_at_block_attempt!(checked_out, agent_id, fn _pid ->
        released = Issues.get_issue!(checked_out.id)
        assert released.goal_id == goal.id
        assert released.assignee_id == agent_id
        refute goal_run_runtime_retry?(released.id)
        {:ok, _} = Issues.update_issue(released, %{goal_id: other.id})
      end)

      assert Issues.get_issue!(checked_out.id).goal_id == other.id
      goal_run_assert_released!(checked_out.id, agent_id)
    end

    test "a goal move on a rebound checkout releases the row read under the lock", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      {:ok, other} = Cympho.Goals.create_goal(%{title: "Other goal", company_id: company.id})
      checked_out = goal_run_block_checkout!(company, goal, agent)
      issue_id = checked_out.id

      goal_run_at_block_attempt!(checked_out, agent_id, fn _pid ->
        failed_id =
          Repo.one!(
            from(r in Run,
              where: r.issue_id == ^issue_id,
              order_by: [desc: r.creation_ordinal],
              limit: 1,
              select: r.id
            )
          )

        {:ok, bound} = Issues.bind_checkout_run(issue_id, agent_id, failed_id)
        {:ok, _} = Issues.update_issue(bound, %{goal_id: other.id})
      end)

      assert Issues.get_issue!(issue_id).goal_id == other.id
      goal_run_assert_released!(issue_id, agent_id)
    end

    test "the block locks the exact issue before its write in the transaction", %{
      company: company,
      goal: goal,
      agent: agent,
      agent_id: agent_id
    } do
      _run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      checked_out = goal_run_block_checkout!(company, goal, agent)
      issue_id = checked_out.id
      {:ok, dumped_id} = Ecto.UUID.dump(issue_id)
      parent = self()
      tag = make_ref()
      on_exit(fn -> :telemetry.detach(tag) end)

      try do
        goal_run_at_block_attempt!(checked_out, agent_id, fn pid ->
          # Same agent and a bound checkout as in the successor test; only the run is ours.
          failed_id =
            Repo.one!(
              from(r in Run,
                where: r.issue_id == ^issue_id,
                order_by: [desc: r.creation_ordinal],
                limit: 1,
                select: r.id
              )
            )

          {:ok, _} = Issues.bind_checkout_run(issue_id, agent_id, failed_id)

          :ok =
            :telemetry.attach(
              tag,
              [:cympho, :repo, :query],
              fn _event, _measurements, meta, _config ->
                if self() == pid do
                  target? = issue_id in (meta.cast_params || []) or dumped_id in meta.params

                  case Regex.run(~r/\bFOR (?:NO KEY )?UPDATE\b/, meta.query) do
                    [mode] ->
                      send(parent, {tag, {meta.source, mode, target?, Repo.in_transaction?()}})

                    nil ->
                      cond do
                        meta.source == "issues" and target? and
                            String.starts_with?(meta.query, "UPDATE ") ->
                          send(parent, {tag, {:write, Repo.in_transaction?()}})

                        Regex.match?(~r/^(?:commit|rollback|release savepoint)\b/i, meta.query) ->
                          send(parent, {tag, :transaction_end})

                        true ->
                          :ok
                      end
                  end
                end
              end,
              nil
            )
        end)

        # Read the stream in order, not by selectively receiving a lock and then a write.
        assert_receive {^tag, first}, 0
        assert first == {"issues", "FOR UPDATE", true, true}
        assert_receive {^tag, second}, 0
        assert second == {:write, true}
        blocked = Issues.get_issue!(issue_id)
        assert blocked.status == :blocked
        assert is_nil(blocked.checkout_run_id) and is_nil(blocked.checked_out_at)
      after
        :telemetry.detach(tag)
      end
    end
  end

  describe "shutdown environment ownership" do
    setup %{company: company} do
      shutdown_suspend_app_dispatcher!()
      cwd = Path.join("/tmp", "cympho-shutdown-#{System.unique_integer([:positive])}")
      File.mkdir_p!(cwd)
      on_exit(fn -> File.rm_rf!(cwd) end)
      assert Cympho.Workspace.safe_host_cwd?(cwd)

      stop = fn pid, reason ->
        if reason == {:shutdown, :company_paused} do
          # Exercise the heartbeat branch, not just terminate/2 with its reason.
          ref = Process.monitor(pid)
          {:ok, _} = Companies.execute_company_update(company, %{status: "paused"})
          send(pid, :heartbeat_tick)
          assert_receive {:DOWN, ^ref, :process, ^pid, ^reason}, 5_000
          :ok
        else
          GenServer.stop(pid, reason)
        end
      end

      %{shutdown_cwd: cwd, shutdown_stop: stop}
    end

    for old_active? <- [false, true],
        reason <- [
          {:shutdown, "Hands-off run ended: spend_limit"},
          {:shutdown, :company_paused},
          {:runtime_stop, "operator stop"},
          :shutdown_test_failure
        ] do
      test "shutdown preserves successor Fake workspace; " <>
             "old heartbeat active=#{old_active?}, reason=#{inspect(reason)}",
           %{agent: agent, shutdown_stop: stop} = ctx do
        old_active? = unquote(old_active?)
        reason = unquote(Macro.escape(reason))
        ordinary? = reason == {:runtime_stop, "operator stop"}

        with_shutdown_workspace_session(ctx, ordinary?, fn pid, bound, _pw, workspace, handle ->
          old_run = Repo.get!(Run, bound.checkout_run_id)

          if not old_active? do
            # Seed terminal status without the engine's checkout and workspace side effects.
            old_run
            |> Run.fail_changeset(%{error_reason: "manual_test_failure"})
            |> Repo.update!()
          end

          successor_run =
            Cympho.GoalRunsFixtures.agent_run!(agent, bound, %{
              status: "running",
              started_at: DateTime.utc_now() |> DateTime.truncate(:second),
              completed_at: nil
            })

          {:ok, successor_checkout} =
            bound
            |> Cympho.Issues.Issue.changeset(%{checkout_run_id: successor_run.id})
            |> Repo.update()

          assert successor_checkout.execution_workspace_id == workspace.id
          assert successor_checkout.checked_out_at == bound.checked_out_at
          assert successor_checkout.lock_version == bound.lock_version

          if reason == {:shutdown, :company_paused} do
            assert {:ok, %Agent{status: :running}} =
                     Agents.update_agent_status(agent, %{status: :running})
          end

          :ok = stop.(pid, reason)

          if reason == {:shutdown, :company_paused} do
            assert Repo.get!(Agent, agent.id).status == :running
          end

          assert {:ok, _} = Cympho.Workspaces.Drivers.Fake.execute(handle, "echo ok", %{})

          assert Cympho.Workspaces.get_execution_workspace!(workspace.id).provider_ref ==
                   handle.provider_ref

          current = Issues.get_issue!(bound.id)
          assert current.status == :in_progress
          assert current.checkout_run_id == successor_run.id
          assert current.assignee_id == agent.id
          assert current.execution_workspace_id == workspace.id
          assert current.checked_out_at == successor_checkout.checked_out_at
          assert current.lock_version == successor_checkout.lock_version
          assert Repo.get!(Run, successor_run.id).status == "running"
          settled = Repo.get!(Run, old_run.id)
          assert settled.status == if(old_active?, do: "running", else: "failed")
          assert settled.input_tokens == 1_200
          assert settled.output_tokens == 300
          assert Decimal.eq?(settled.cost_usd, Decimal.new("0.42"))
          assert [ledger] = Cympho.Finances.list_token_usages(bound.company_id)
          assert ledger.heartbeat_run_id == old_run.id
          assert ledger.total_tokens == 1_500
          assert Decimal.eq?(ledger.cost_usd, Decimal.new("0.42"))
          assert Decimal.eq?(Repo.get!(Run, successor_run.id).cost_usd, Decimal.new("0"))
        end)
      end
    end

    test "shutdown preserves a changed Fake workspace on the same active checkout",
         %{shutdown_stop: stop} = ctx do
      with_shutdown_workspace_session(ctx, false, fn pid, bound, pw, old_workspace, _handle ->
        {new_workspace, new_handle} = shutdown_fake_workspace!(bound, pw, "Workspace B")
        refute new_workspace.id == old_workspace.id

        {:ok, replacement} =
          bound
          |> Cympho.Issues.Issue.changeset(%{execution_workspace_id: new_workspace.id})
          |> Repo.update()

        assert replacement.checkout_run_id == bound.checkout_run_id
        assert replacement.checked_out_at == bound.checked_out_at
        assert replacement.lock_version == bound.lock_version
        :ok = stop.(pid, {:runtime_stop, "operator stop"})

        assert {:ok, _} = Cympho.Workspaces.Drivers.Fake.execute(new_handle, "echo ok", %{})

        assert Cympho.Workspaces.get_execution_workspace!(new_workspace.id).provider_ref ==
                 new_handle.provider_ref

        current = Issues.get_issue!(bound.id)
        assert current.status == :in_progress
        assert current.company_id == bound.company_id
        assert current.assignee_id == bound.assignee_id
        assert current.checkout_run_id == bound.checkout_run_id
        assert current.checked_out_at == bound.checked_out_at
        assert current.lock_version == bound.lock_version
        assert current.execution_workspace_id == new_workspace.id
        assert Repo.get!(Run, bound.checkout_run_id).status == "running"
      end)
    end

    test "shutdown preserves the Fake workspace and heartbeat when only the assignee changed",
         %{company: company, shutdown_stop: stop} = ctx do
      with_shutdown_workspace_session(ctx, false, fn pid, bound, _pw, workspace, handle ->
        {:ok, other} =
          Agents.create_agent(%{
            name: "Reassigned Engineer",
            role: "engineer",
            company_id: company.id,
            adapter: :claude_code,
            adapter_type: "claude_code"
          })

        {:ok, reassigned} =
          bound
          |> Cympho.Issues.Issue.changeset(%{assignee_id: other.id})
          |> Repo.update()

        # Nothing but the assignee differs from the session's snapshot.
        assert reassigned.checkout_run_id == bound.checkout_run_id
        assert reassigned.checked_out_at == bound.checked_out_at
        assert reassigned.lock_version == bound.lock_version
        assert reassigned.execution_workspace_id == workspace.id
        :ok = stop.(pid, {:runtime_stop, "operator stop"})

        assert {:ok, _} = Cympho.Workspaces.Drivers.Fake.execute(handle, "echo ok", %{})

        assert Cympho.Workspaces.get_execution_workspace!(workspace.id).provider_ref ==
                 handle.provider_ref

        current = Issues.get_issue!(bound.id)
        assert current.status == :in_progress
        assert current.assignee_id == other.id
        assert current.checkout_run_id == bound.checkout_run_id
        assert current.checked_out_at == bound.checked_out_at
        assert current.lock_version == bound.lock_version
        assert current.execution_workspace_id == workspace.id
        assert Repo.get!(Run, bound.checkout_run_id).status == "running"
      end)
    end

    for {old_active?, release_fails?, live_worker?} <- [
          {false, false, false},
          {true, false, false},
          {true, true, false},
          {true, false, true},
          {false, false, true},
          {false, true, false}
        ],
        reason <- [
          {:shutdown, "Hands-off run ended: spend_limit"},
          {:shutdown, :company_paused},
          {:runtime_stop, "operator stop"},
          :shutdown_test_failure
        ],
        old_active? or not (release_fails? or live_worker?) or
          reason == {:runtime_stop, "operator stop"} do
      test "owned shutdown; old heartbeat active=#{old_active?}, " <>
             "environment release fails=#{release_fails?}, " <>
             "live issue worker=#{live_worker?}, reason=#{inspect(reason)}",
           %{shutdown_stop: stop} = ctx do
        old_active? = unquote(old_active?)
        release_fails? = unquote(release_fails?)
        live_worker? = unquote(live_worker?)
        reason = unquote(Macro.escape(reason))
        terminal_status = if reason == :shutdown_test_failure, do: "failed", else: "cancelled"

        with_shutdown_workspace_session(ctx, false, fn pid, snapshot, _pw, own_ew, own_handle ->
          issue_id = snapshot.id
          old_run_id = snapshot.checkout_run_id
          old_run = Repo.get!(Run, old_run_id)

          before_stop =
            if old_active? do
              old_run
            else
              # Change the status, not the checkout or the provider state.
              old_run |> Ecto.Changeset.change(status: terminal_status) |> Repo.update!()
            end

          # This worker belongs to the issue, but not to the controller's session.
          extra_worker =
            if live_worker? do
              Cympho.AdapterSessions.spawn_registered(
                make_ref(),
                [runtime_issue_id: issue_id],
                fn ->
                  receive do
                    :finish_cleanup -> :ok
                  end
                end
              )
            end

          try do
            if release_fails? do
              parent = self()

              with_mock Cympho.Workspaces, [:passthrough],
                cancel_and_release_for_issue: fn current, _opts ->
                  billed = Repo.get!(Run, old_run_id).input_tokens
                  rows = length(Cympho.Finances.list_token_usages(current.company_id))

                  send(
                    parent,
                    {:release_attempt, current, Repo.in_transaction?(), {billed, rows}}
                  )

                  {:error, :release_failed}
                end do
                options = [
                  format: "[$level] $metadata$message\n",
                  metadata: [:component, :company_id, :issue_id, :agent_id, :run_id, :reason],
                  colors: [enabled: false]
                ]

                assert {:ok, log} =
                         ExUnit.CaptureLog.with_log(options, fn -> stop.(pid, reason) end)

                assert_received {:release_attempt, attempted, in_transaction?, billed}

                # The stopped turn's bill and its ledger row exist before the first release attempt.
                assert billed == {1_200, 1}

                assert %Cympho.Issues.Issue{id: ^issue_id, checkout_run_id: ^old_run_id} =
                         attempted

                assert in_transaction?
                refute_received {:release_attempt, _, _, _}
                assert :meck.validate(Cympho.Workspaces)

                assert [warning] =
                         log
                         |> String.split("\n")
                         |> Enum.filter(&String.contains?(&1, "shutdown cleanup incomplete"))

                assert warning =~ "[warning]"
                assert warning =~ "component=orchestrator "
                assert warning =~ "company_id=#{snapshot.company_id} "
                assert warning =~ "issue_id=#{issue_id} "
                assert warning =~ "agent_id=#{snapshot.assignee_id} "
                assert warning =~ "run_id=#{old_run_id} "
                assert warning =~ "reason=:release_failed "
              end
            else
              :ok = stop.(pid, reason)
            end

            refute Process.alive?(pid)

            if live_worker? do
              assert Process.alive?(extra_worker)
              assert {:ok, [^extra_worker]} = Cympho.AdapterSessions.owners_for_issue(issue_id)
              assert {:messages, messages} = Process.info(extra_worker, :messages)
              refute Enum.any?(messages, &match?({:cancel_session, _, _}, &1))
            end

            vetoed? = release_fails? or live_worker?
            current = Issues.get_issue!(issue_id)
            settled = Repo.get!(Run, old_run_id)
            assert current.assignee_id == snapshot.assignee_id
            assert current.execution_workspace_id == snapshot.execution_workspace_id

            if old_active? and not vetoed? do
              assert current.status == :todo
              assert is_nil(current.checkout_run_id)
              assert is_nil(current.checked_out_at)
              assert settled.status == terminal_status
            else
              # Even a successful terminal cancelling fallback releases only the environment.
              assert current.status == snapshot.status
              assert current.checkout_run_id == old_run_id
              assert current.checked_out_at == snapshot.checked_out_at
              assert current.lock_version == snapshot.lock_version
              assert settled.status == before_stop.status
              assert settled.completed_at == before_stop.completed_at
            end

            provider_ref = Cympho.Workspaces.get_execution_workspace!(own_ew.id).provider_ref

            if vetoed? or (not old_active? and reason == :shutdown_test_failure) do
              assert {:ok, _} =
                       Cympho.Workspaces.Drivers.Fake.execute(own_handle, "echo retained", %{})

              assert provider_ref == own_handle.provider_ref
            else
              assert {:error, :released} =
                       Cympho.Workspaces.Drivers.Fake.execute(own_handle, "echo gone", %{})

              assert is_nil(provider_ref)
            end

            assert settled.input_tokens == 1_200
            assert settled.output_tokens == 300
            assert Decimal.eq?(settled.cost_usd, Decimal.new("0.42"))
            assert [ledger] = Cympho.Finances.list_token_usages(snapshot.company_id)
            assert ledger.heartbeat_run_id == old_run_id
            assert ledger.total_tokens == 1_500
            assert Decimal.eq?(ledger.cost_usd, Decimal.new("0.42"))
          after
            if extra_worker do
              ref = Process.monitor(extra_worker)
              send(extra_worker, :finish_cleanup)
              assert_receive {:DOWN, ^ref, :process, ^extra_worker, exit_reason}, 5_000
              assert exit_reason in [:normal, :noproc]
            end
          end
        end)
      end
    end

    # These two guards call the real callback with no adapter worker or report. The only
    # preliminary get_run/1 is the shutdown lookup, and no accounting lock enters the trace.
    defp shutdown_guard_fixture!(%{company: company, agent: agent, shutdown_cwd: cwd}) do
      {:ok, project} =
        Cympho.Projects.create_project(%{
          name: "Owned Proj",
          prefix: "ENVO",
          company_id: company.id
        })

      {:ok, pw} =
        Cympho.Workspaces.create_project_workspace(%{
          name: "Owned PW #{System.unique_integer([:positive])}",
          company_id: company.id,
          project_id: project.id,
          default_ref: "main",
          is_primary: true,
          source_type: "local",
          cwd: cwd
        })

      {:ok, task} =
        Issues.create_issue(%{
          title: "Owned shutdown",
          status: :todo,
          company_id: company.id,
          project_id: project.id,
          assignee_id: agent.id,
          assigned_role: "engineer"
        })

      {workspace, handle} = shutdown_fake_workspace!(task, pw, "Owned EW")
      {:ok, task} = Issues.update_issue(task, %{execution_workspace_id: workspace.id})
      {:ok, checked_out} = Issues.checkout_issue(task, agent.id)

      run =
        Cympho.GoalRunsFixtures.agent_run!(agent, checked_out, %{
          status: "running",
          completed_at: nil
        })

      {:ok, bound} = Issues.bind_checkout_run(task.id, agent.id, run.id)
      assert bound.status == :in_progress
      assert bound.assignee_id == agent.id
      assert bound.checkout_run_id == run.id
      refute is_nil(bound.checked_out_at)
      assert bound.execution_workspace_id == workspace.id
      assert is_nil(Orchestrator.whereis(task.id))
      assert {:ok, []} = Cympho.AdapterSessions.owners_for_issue(task.id)
      {%Orchestrator{issue: bound, agent_id: agent.id, run_id: run.id}, run, workspace, handle}
    end

    test "non-cancelling shutdown skips the workspace when the locked heartbeat is terminal",
         ctx do
      {session, active, workspace, handle} = shutdown_guard_fixture!(ctx)
      run_id = active.id
      caller = self()
      assert active.status == "running"

      with_mocks([
        {Cympho.HeartbeatEngine, [:passthrough],
         [
           get_run: fn
             ^run_id when self() == caller ->
               active
               |> Run.fail_changeset(%{error_reason: "manual_test_failure"})
               |> Repo.update!()

               {:ok, active}

             other_id ->
               :meck.passthrough([other_id])
           end
         ]},
        {Cympho.Workspaces, [:passthrough], []}
      ]) do
        assert :ok = Orchestrator.terminate(:shutdown_test_failure, session)
        assert :meck.num_calls(Cympho.HeartbeatEngine, :get_run, [run_id], caller) == 1
        refute :meck.called(Cympho.Workspaces, :cancel_and_release_for_issue, [:_, :_], caller)
      end

      assert {:ok, _} = Cympho.Workspaces.Drivers.Fake.execute(handle, "echo retained", %{})

      assert Cympho.Workspaces.get_execution_workspace!(workspace.id).provider_ref ==
               handle.provider_ref

      current = Issues.get_issue!(session.issue.id)
      assert current.status == session.issue.status
      assert current.assignee_id == session.issue.assignee_id
      assert current.checkout_run_id == run_id
      assert current.checked_out_at == session.issue.checked_out_at
      assert current.lock_version == session.issue.lock_version
      assert current.execution_workspace_id == workspace.id
      terminal = Repo.get!(Run, run_id)
      assert terminal.status == "failed"
      assert terminal.error_reason == "manual_test_failure"
    end

    test "owned shutdown locks the issue then its heartbeat before the first workspace call",
         ctx do
      {session, active, _workspace, _handle} = shutdown_guard_fixture!(ctx)
      issue_id = session.issue.id
      company_id = session.issue.company_id
      run_id = active.id
      caller = self()
      tag = make_ref()
      on_exit(fn -> :telemetry.detach(tag) end)

      :ok =
        :telemetry.attach(
          tag,
          [:cympho, :repo, :query],
          fn _, _, metadata, _ ->
            if self() == caller do
              sql = String.upcase(metadata.query)

              cond do
                metadata.source in ["issues", "heartbeat_runs"] and
                  String.starts_with?(sql, "SELECT ") and String.ends_with?(sql, " FOR UPDATE") ->
                  send(caller, {tag, {:lock, metadata.source, metadata.cast_params}})

                String.starts_with?(sql, ["COMMIT", "ROLLBACK", "RELEASE SAVEPOINT"]) ->
                  send(caller, {tag, :transaction_ended})

                true ->
                  :ok
              end
            end
          end,
          nil
        )

      try do
        with_mock Cympho.Workspaces, [:passthrough],
          cancel_and_release_for_issue: fn current, opts ->
            send(caller, {tag, {:workspace, current, opts, Repo.in_transaction?()}})
            {:error, :release_failed}
          end do
          assert :ok = Orchestrator.terminate(:shutdown_test_failure, session)
        end
      after
        :telemetry.detach(tag)
      end

      # Read the next tagged event, not three selective receives that could match out of order.
      events =
        for _ <- 1..3 do
          assert_received {^tag, event}
          event
        end

      assert [
               {:lock, "issues", [^issue_id]},
               {:lock, "heartbeat_runs", [^run_id]},
               {:workspace, %Cympho.Issues.Issue{id: ^issue_id, checkout_run_id: ^run_id},
                %{reason: "orchestrator_shutdown", company_id: ^company_id}, true}
             ] = events

      assert Repo.get!(Run, run_id).status == "running"
      current = Issues.get_issue!(issue_id)
      assert current.status == :in_progress
      assert current.checkout_run_id == run_id
      assert current.checked_out_at == session.issue.checked_out_at
      assert current.lock_version == session.issue.lock_version
    end

    for {reason, seeded, status} <- [
          {:issue_deleted, "running", "failed"},
          {:shutdown, "running", "cancelled"},
          {:shutdown, "failed", "failed"}
        ] do
      test "shutdown ends only the active run of a deleted task; " <>
             "reason=#{inspect(reason)}, heartbeat=#{seeded}",
           ctx do
        seeded = unquote(seeded)
        {session, run, _workspace, _handle} = shutdown_guard_fixture!(ctx)

        if seeded == "failed" do
          run |> Run.fail_changeset(%{error_reason: "manual_test_failure"}) |> Repo.update!()
        end

        :ok = Issues.delete_issue(session.issue)
        before = Repo.get!(Run, run.id)
        assert %Run{status: ^seeded, issue_id: nil} = before

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert :ok = Orchestrator.terminate(unquote(reason), session)
          end)

        refute log =~ "shutdown cleanup incomplete"
        ended = Repo.get!(Run, run.id)
        assert ended.status == unquote(status)
        refute is_nil(ended.completed_at)
        if seeded == "failed", do: assert(ended == before)
      end
    end

    test "shutdown with run_id nil releases only when unbound checkout " <>
           "and lock_version still match",
         %{shutdown_stop: stop} = ctx do
      with_nil_run_checkout(ctx, :exact, fn pid, _current, workspace, handle ->
        :ok = stop.(pid, :shutdown)
        assert {:error, :released} = Cympho.Workspaces.Drivers.Fake.execute(handle, "echo x", %{})
        assert is_nil(Cympho.Workspaces.get_execution_workspace!(workspace.id).provider_ref)
      end)
    end

    for mismatch <- [:version, :bound, :time] do
      test "nil-run shutdown preserves the Fake workspace on a #{mismatch} mismatch",
           %{shutdown_stop: stop} = ctx do
        with_nil_run_checkout(ctx, unquote(mismatch), fn pid, _current, workspace, handle ->
          with_mock Cympho.Workspaces, [:passthrough], [] do
            log = ExUnit.CaptureLog.capture_log(fn -> :ok = stop.(pid, :shutdown) end)
            refute log =~ "shutdown cleanup incomplete"
            refute called(Cympho.Workspaces.cancel_and_release_for_issue(:_, :_))
          end

          assert {:ok, _} = Cympho.Workspaces.Drivers.Fake.execute(handle, "echo ok", %{})

          assert Cympho.Workspaces.get_execution_workspace!(workspace.id).provider_ref ==
                   handle.provider_ref
        end)
      end
    end

    test "an exact unbound shutdown logs a returned release error once",
         %{shutdown_stop: stop} = ctx do
      with_nil_run_checkout(ctx, :exact, fn pid, current, workspace, handle ->
        parent = self()
        issue_id = current.id
        company_id = current.company_id

        with_mock Cympho.Workspaces, [:passthrough],
          cancel_and_release_for_issue: fn issue_or_id, opts ->
            send(parent, {:unbound_release_attempt, issue_or_id, opts})
            {:error, :release_failed}
          end do
          log =
            ExUnit.CaptureLog.capture_log(
              [
                level: :warning,
                format: {__MODULE__, :format_unbound_cleanup_log},
                metadata: :all,
                colors: [enabled: false]
              ],
              fn -> :ok = stop.(pid, :shutdown) end
            )

          assert_received {:unbound_release_attempt, %{id: ^issue_id, checkout_run_id: nil},
                           %{reason: "orchestrator_shutdown", company_id: ^company_id}}

          refute_received {:unbound_release_attempt, _, _}

          assert [warning] =
                   log
                   |> String.split("\n")
                   |> Enum.filter(&String.contains?(&1, "shutdown cleanup incomplete"))

          metadata = %{
            agent_id: current.assignee_id,
            company_id: company_id,
            component: "orchestrator",
            issue_id: issue_id,
            reason: ":release_failed",
            run_id: nil
          }

          assert warning == "warning shutdown cleanup incomplete #{inspect(metadata)}"
        end

        assert {:ok, _} = Cympho.Workspaces.Drivers.Fake.execute(handle, "echo ok", %{})

        assert Cympho.Workspaces.get_execution_workspace!(workspace.id).provider_ref ==
                 handle.provider_ref
      end)
    end

    test "nil-run shutdown on a failure exit leaves its exactly owned Fake workspace alone",
         %{shutdown_stop: stop} = ctx do
      with_nil_run_checkout(ctx, :exact, fn pid, _current, workspace, handle ->
        with_mock Cympho.Workspaces, [:passthrough], [] do
          log =
            ExUnit.CaptureLog.capture_log(fn -> :ok = stop.(pid, :shutdown_test_failure) end)

          refute log =~ "shutdown cleanup incomplete"
          refute called(Cympho.Workspaces.cancel_and_release_for_issue(:_, :_))
        end

        assert {:ok, _} = Cympho.Workspaces.Drivers.Fake.execute(handle, "echo ok", %{})

        assert Cympho.Workspaces.get_execution_workspace!(workspace.id).provider_ref ==
                 handle.provider_ref
      end)
    end

    test "an exact unbound shutdown locks the issue before the workspace call",
         %{shutdown_stop: stop} = ctx do
      with_nil_run_checkout(ctx, :exact, fn pid, current, _workspace, _handle ->
        parent = self()
        issue_id = current.id
        tag = make_ref()
        on_exit(fn -> :telemetry.detach(tag) end)

        :ok =
          :telemetry.attach(
            tag,
            [:cympho, :repo, :query],
            fn _, _, metadata, _ ->
              if self() == pid do
                sql = String.upcase(metadata.query)

                cond do
                  metadata.source == "issues" and String.starts_with?(sql, "SELECT ") and
                      String.ends_with?(sql, " FOR UPDATE") ->
                    send(parent, {tag, {:lock, metadata.cast_params}})

                  String.starts_with?(sql, ["COMMIT", "ROLLBACK", "RELEASE SAVEPOINT"]) ->
                    send(parent, {tag, :transaction_ended})

                  true ->
                    :ok
                end
              end
            end,
            nil
          )

        try do
          with_mock Cympho.Workspaces, [:passthrough],
            cancel_and_release_for_issue: fn issue, _opts ->
              send(parent, {tag, {:workspace, issue.id, Repo.in_transaction?()}})
              {:error, :release_failed}
            end do
            ExUnit.CaptureLog.capture_log(fn -> :ok = stop.(pid, :shutdown) end)
          end
        after
          :telemetry.detach(tag)
        end

        events =
          Stream.repeatedly(fn ->
            receive do
              {^tag, event} -> event
            after
              0 -> nil
            end
          end)
          |> Enum.take_while(& &1)

        # The tagged event right before the one workspace call is this issue's row lock,
        # with no transaction end between them.
        assert [{:workspace, ^issue_id, true}] =
                 Enum.filter(events, &match?({:workspace, _, _}, &1))

        at = Enum.find_index(events, &match?({:workspace, _, _}, &1))
        assert at > 0
        assert Enum.at(events, at - 1) == {:lock, [issue_id]}
      end)
    end

    test "normal shutdown drains a stopped worker's report without finalizing its active run", %{
      company: company,
      agent: agent,
      issue: issue
    } do
      {:ok, checked_out} = Issues.checkout_issue(issue, agent.id)

      run =
        Cympho.GoalRunsFixtures.agent_run!(agent, checked_out, %{
          status: "running",
          started_at: DateTime.utc_now() |> DateTime.truncate(:second),
          completed_at: nil
        })

      {:ok, bound} = Issues.bind_checkout_run(issue.id, agent.id, run.id)
      assert bound.status == :in_progress
      assert bound.assignee_id == agent.id
      assert bound.checkout_run_id == run.id
      refute is_nil(bound.checked_out_at)
      assert Repo.get!(Run, run.id).input_tokens == 0
      assert Cympho.Finances.list_token_usages(company.id) == []
      assert Cympho.Finances.list_finance_events(company.id) == []

      session_id = "session-normal-stopped-#{run.id}"

      session = %Orchestrator{
        issue: bound,
        agent_id: agent.id,
        session_id: session_id,
        run_id: run.id
      }

      parent = self()

      try do
        worker =
          Cympho.AdapterSessions.spawn_registered(session_id, [runtime_issue_id: issue.id], fn ->
            receive do
              :finish_turn ->
                result = %{
                  "usage" => %{"input_tokens" => 1_200, "output_tokens" => 300},
                  "total_cost_usd" => 0.42
                }

                send(parent, {:turn_completed, session_id, result})

              {:cancel_session, ^session_id, _reason} ->
                :ok
            end
          end)

        ref = Process.monitor(worker)
        send(worker, :finish_turn)
        assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 5_000
        assert :ok = Orchestrator.terminate(:normal, session)
      after
        :ok = Cympho.AdapterSessions.cancel_and_wait(session_id, :shutdown, 5_000)
      end

      settled = Repo.get!(Run, run.id)
      assert settled.status == "running"
      assert is_nil(settled.completed_at)
      assert settled.input_tokens == 1_200
      assert settled.output_tokens == 300
      assert Decimal.eq?(settled.cost_usd, Decimal.new("0.42"))
      fields = [:status, :assignee_id, :checkout_run_id, :checked_out_at, :lock_version]
      assert Map.take(Issues.get_issue!(issue.id), fields) == Map.take(bound, fields)

      assert [usage] = Cympho.Finances.list_token_usages(company.id)
      assert usage.heartbeat_run_id == run.id
      assert {usage.input_tokens, usage.output_tokens, usage.total_tokens} == {1_200, 300, 1_500}
      assert Decimal.eq?(usage.cost_usd, Decimal.new("0.42"))
      assert [event] = Cympho.Finances.list_finance_events(company.id)
      assert event.event_type == "token_usage"
      assert event.token_usage_id == usage.id
      assert Decimal.eq?(event.amount_usd, Decimal.new("0.42"))
    end

    for {failure, logged} <- [
          {:returned, ":boom"},
          {:raised, "%RuntimeError{message: \"boom\"}"},
          {:exited, "{:exit, :boom}"}
        ] do
      test "a failed usage drain is logged once and the shutdown cleanup still runs; " <>
             "failure=#{failure}",
           ctx do
        failure = unquote(failure)
        {session, run, workspace, handle} = shutdown_guard_fixture!(ctx)
        run_id = run.id
        session_id = "session-drain-failure-#{run_id}"
        session = %{session | session_id: session_id}
        report = %{"usage" => %{"input_tokens" => 1_200, "output_tokens" => 300}}
        send(self(), {:turn_completed, session_id, report})

        options = [
          level: :warning,
          format: "[$level] $metadata$message\n",
          metadata: [:run_id, :reason],
          colors: [enabled: false]
        ]

        with_mock Cympho.HeartbeatEngine, [:passthrough],
          record_stopped_turn_usage: fn %Run{id: ^run_id}, _attrs ->
            case failure do
              :returned -> {:error, :boom}
              :raised -> raise "boom"
              :exited -> exit(:boom)
            end
          end do
          assert {:ok, log} =
                   ExUnit.CaptureLog.with_log(options, fn ->
                     Orchestrator.terminate(:shutdown, session)
                   end)

          assert [warning] =
                   log
                   |> String.split("\n")
                   |> Enum.filter(&String.contains?(&1, "failed to settle stopped-turn usage"))

          assert warning =~ "[warning]"
          assert warning =~ "run_id=#{run_id} "
          assert warning =~ "reason=#{unquote(logged)} "
        end

        # The report was consumed, and the guarded finalization ran after the failed drain.
        refute_received {:turn_completed, ^session_id, _}
        settled = Repo.get!(Run, run_id)
        assert settled.status == "cancelled"
        assert settled.input_tokens == 0
        current = Issues.get_issue!(session.issue.id)
        assert is_nil(current.checkout_run_id)
        assert is_nil(current.checked_out_at)

        assert {:error, :released} =
                 Cympho.Workspaces.Drivers.Fake.execute(handle, "echo gone", %{})

        assert is_nil(Cympho.Workspaces.get_execution_workspace!(workspace.id).provider_ref)
      end
    end
  end

  describe "settled end-alert" do
    alias Cympho.{AgentActions, GoalRuns, GoalRunsFixtures, HeartbeatEngine, Notifications, Users}
    alias Cympho.GoalRuns.GoalRun

    test "complete_goal constructs the end alert after closing-turn spend and run settle" do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      %{planning: planning, checked_out: checked_out, run: run, done: done, ctx: ctx} =
        settled_alert_fixture!()

      GoalRunsFixtures.spend!(done, ctx.ceo, "0.75")
      user_id = ctx.user.id
      run_id = run.id
      goal_id = ctx.goal.id
      action = settled_complete_action(goal_id, done)

      closing_result = %{
        "total_cost_usd" => "2.50",
        "usage" => %{"input_tokens" => 120, "output_tokens" => 35},
        "content" => [
          %{
            "type" => "text",
            "text" => """
            Wrapping up the run.

            ```cympho-actions
            #{Jason.encode!(%{"actions" => [action]})}
            ```
            """
          }
        ]
      }

      MockAdapter.script(ctx.ceo.id, planning.id, [%{result: closing_result}])

      with_mocks([
        {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]},
        {Notifications, [:passthrough],
         [
           notify_async: fn subject, body, target_user_id, metadata ->
             [hb] = HeartbeatEngine.list_runs_for_issue(planning.id)
             usage = Repo.get_by(Cympho.Finances.TokenUsage, heartbeat_run_id: hb.id)
             observed = {hb.status, usage && usage.cost_usd}
             send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata, observed})
             {:ok, self()}
           end
         ]}
      ]) do
        assert {:ok, pid} = Orchestrator.start_and_run(checked_out, ctx.ceo.id)
        ref = Process.monitor(pid)

        try do
          assert :ok = wait_until_stopped(pid)
        after
          needs_kill? = Process.alive?(pid)
          if needs_kill?, do: Process.exit(pid, :kill)
          assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
          unless needs_kill?, do: assert(reason in [:normal, :noproc])
        end

        assert_receive {:notify_enqueued, ^user_id, "Hands-off run ended: Goal met", body,
                        %{type: "goal_run_ended", goal_run_id: ^run_id, goal_id: ^goal_id},
                        {"completed", %Decimal{} = cost}},
                       2_000

        assert Decimal.equal?(cost, Decimal.new("2.50"))
        refute_received {:notify_enqueued, _, _, _, _, _}

        assert body ==
                 "#{ctx.company.name}: #{ctx.goal.title}\n" <>
                   "Goal met.\n" <>
                   "Recorded spend $3.25 of $1,500 and used 1 of 400 runs.\n" <>
                   "No task under this goal is left open.\n" <>
                   "Open the report: #{CymphoWeb.Endpoint.url()}/goals/#{goal_id}/run"
      end
    end

    test "rolled-back batch and turn-finalization crash leave no leaked alert ids" do
      test_pid = self()
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      %{planning: _planning, checked_out: checked_out, run: run, done: done, ctx: ctx} =
        settled_alert_fixture!()

      user_id = ctx.user.id
      run_id = run.id
      goal_id = ctx.goal.id
      complete = settled_complete_action(goal_id, done)
      key = :cympho_goal_run_end_alerts
      assert Process.get(key, :absent) == :absent

      with_mock Notifications, [:passthrough],
        notify_async: fn subject, body, target_user_id, metadata ->
          send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
          {:ok, self()}
        end do
        try do
          # Try the same rollback outside a turn and with an open, empty turn scope.
          for initial <- [:absent, []] do
            if initial == [], do: Process.put(key, [])

            # Action 0 stages the finish; action 1's required-body error rolls it back.
            assert {:error, %Ecto.Changeset{} = cs} =
                     AgentActions.execute(checked_out, ctx.ceo, [
                       complete,
                       %{"type" => "comment", "body" => []}
                     ])

            assert Process.get(key, :absent) == initial
            assert %Cympho.Comments.Comment{} = cs.data
            assert {"can't be blank", [validation: :required]} = Keyword.fetch!(cs.errors, :body)
            assert Repo.get!(GoalRun, run.id).status == :running
            refute_received {:notify_enqueued, _, _, _, _}
          end

          assert :ok = GoalRuns.flush_end_alerts()
          assert Process.get(key, :absent) == :absent
          refute_received {:notify_enqueued, _, _, _, _}

          assert {:ok, _} = AgentActions.execute(checked_out, ctx.ceo, [complete])

          assert_received {:notify_enqueued, ^user_id, "Hands-off run ended: Goal met", _body,
                           %{goal_run_id: ^run_id}}

          refute_received {:notify_enqueued, _, _, _, _}

          # Two queued copies of this ended ID still mean one hand-over.
          Process.put(key, [run_id, run_id])
          assert :ok = GoalRuns.flush_end_alerts()
          assert Process.get(key, :absent) == :absent

          assert_received {:notify_enqueued, ^user_id, "Hands-off run ended: Goal met", _body,
                           %{goal_run_id: ^run_id}}

          refute_received {:notify_enqueued, _, _, _, _}
        after
          Process.delete(key)
        end
      end

      # Crash during Orchestrator finalization after commit abandons queued alerts without leaking.
      %{planning: planning2, checked_out: checked_out2, run: run2, done: done2, ctx: ctx2} =
        settled_alert_fixture!()

      crash_result = settled_alert_result(ctx2, done2)
      MockAdapter.script(ctx2.ceo.id, planning2.id, [%{result: crash_result}])

      log_options = [
        format: "$message $metadata\n",
        metadata: :all,
        colors: [enabled: false]
      ]

      log =
        ExUnit.CaptureLog.capture_log(log_options, fn ->
          with_mocks([
            {Cympho.Adapters, [],
             [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]},
            {HeartbeatEngine, [:passthrough],
             [complete_run: fn _hb_run, _attrs -> exit(:finalize_boom) end]},
            {Notifications, [:passthrough],
             [
               notify_async: fn subject, body, target_user_id, metadata ->
                 send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
                 {:ok, self()}
               end
             ]}
          ]) do
            assert {:ok, pid2} = Orchestrator.start_and_run(checked_out2, ctx2.ceo.id)
            ref2 = Process.monitor(pid2)

            try do
              assert :ok = wait_until_stopped(pid2)
            after
              needs_kill? = Process.alive?(pid2)
              if needs_kill?, do: Process.exit(pid2, :kill)
              assert_receive {:DOWN, ^ref2, :process, ^pid2, reason}, 5_000
              unless needs_kill?, do: assert(reason in [:finalize_boom, :noproc])
            end
          end
        end)

      # The separate OTP crash report can contain the exit reason; check the discard warning.
      assert_discarded = fn captured, agent_id, goal_run_id ->
        message = "GoalRuns: discarded queued end alerts on turn error"

        assert [warning] =
                 captured |> String.split("\n") |> Enum.filter(&String.starts_with?(&1, message))

        assert warning =~ "goal_run_id=#{goal_run_id} "
        assert warning =~ "agent_id=#{agent_id} "
        assert warning =~ "error_kind=exit "
        refute warning =~ "error="
        refute warning =~ "finalize_boom"
      end

      assert_discarded.(log, ctx2.ceo.id, run2.id)
      assert Repo.get!(GoalRun, run2.id).status == :ended
      refute_received {:notify_enqueued, _, _, _, _}

      # Both callbacks run here with the earlier, deliverable ID in the enclosing scope.
      try do
        Process.put(key, [run_id])

        for outcome <- [:exit, :ok] do
          %{checked_out: checked_out_cb, run: run_cb, done: done_cb, ctx: ctx_cb} =
            settled_alert_fixture!()

          hb_cb =
            GoalRunsFixtures.agent_run!(ctx_cb.ceo, checked_out_cb, %{
              status: "running",
              started_at: DateTime.utc_now() |> DateTime.truncate(:second),
              completed_at: nil
            })

          cb_session = %Orchestrator{
            issue: checked_out_cb,
            agent_id: ctx_cb.ceo.id,
            run_id: hb_cb.id,
            session_id: "cb-session-#{System.unique_integer([:positive])}"
          }

          turn = {:turn_completed, cb_session.session_id, settled_alert_result(ctx_cb, done_cb)}

          with_mock Notifications, [:passthrough],
            notify_async: fn subject, body, target_user_id, metadata ->
              send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
              {:ok, self()}
            end do
            if outcome == :exit do
              cb_log =
                ExUnit.CaptureLog.capture_log(log_options, fn ->
                  with_mock HeartbeatEngine, [:passthrough],
                    complete_run: fn _hb_run, _attrs -> exit(:finalize_boom) end do
                    assert :finalize_boom = catch_exit(Orchestrator.handle_info(turn, cb_session))
                  end
                end)

              assert_discarded.(cb_log, ctx_cb.ceo.id, run_cb.id)
            else
              assert {:stop, :normal, _} = Orchestrator.handle_info(turn, cb_session)
              assert Repo.get!(Run, hb_cb.id).status == "completed"
              cb_user_id = ctx_cb.user.id
              cb_run_id = run_cb.id

              assert_received {:notify_enqueued, ^cb_user_id, "Hands-off run ended: Goal met",
                               _body, %{goal_run_id: ^cb_run_id}}
            end

            assert Repo.get!(GoalRun, run_cb.id).status == :ended
            assert Process.get(key, :absent) == [run_id]
            refute_received {:notify_enqueued, _, _, _, _}
          end
        end
      after
        Process.delete(key)
      end

      # A throw with no enclosing scope: the discard is logged with its kind and the key is removed.
      %{checked_out: checked_out_t, run: run_t, done: done_t, ctx: ctx_t} =
        settled_alert_fixture!()

      hb_t =
        GoalRunsFixtures.agent_run!(ctx_t.ceo, checked_out_t, %{
          status: "running",
          started_at: DateTime.utc_now() |> DateTime.truncate(:second),
          completed_at: nil
        })

      session_t = %Orchestrator{
        issue: checked_out_t,
        agent_id: ctx_t.ceo.id,
        run_id: hb_t.id,
        session_id: "throw-session-#{System.unique_integer([:positive])}"
      }

      turn_t = {:turn_completed, session_t.session_id, settled_alert_result(ctx_t, done_t)}
      assert Process.get(key, :absent) == :absent

      throw_log =
        ExUnit.CaptureLog.capture_log(log_options, fn ->
          with_mocks([
            {Notifications, [:passthrough],
             [
               notify_async: fn s, b, t, m ->
                 send(test_pid, {:notify_enqueued, t, s, b, m})
                 {:ok, self()}
               end
             ]},
            {HeartbeatEngine, [:passthrough],
             [complete_run: fn _hb, _attrs -> throw(:finalize_boom) end]}
          ]) do
            assert :finalize_boom = catch_throw(Orchestrator.handle_info(turn_t, session_t))
          end
        end)

      assert [warning] =
               throw_log
               |> String.split("\n")
               |> Enum.filter(
                 &String.starts_with?(&1, "GoalRuns: discarded queued end alerts on turn error")
               )

      assert warning =~ "goal_run_id=#{run_t.id} "
      assert warning =~ "error_kind=throw "
      assert warning =~ "company_id=#{ctx_t.company.id} "
      assert warning =~ "issue_id=#{checked_out_t.id} "
      assert Process.get(key, :absent) == :absent
      assert Repo.get!(GoalRun, run_t.id).status == :ended
      refute_received {:notify_enqueued, _, _, _, _}
    end

    defp settled_complete_action(goal_id, done) do
      %{
        "type" => "complete_goal",
        "goal_id" => goal_id,
        "evidence" => "#{done.identifier} is live."
      }
    end

    defp settled_alert_result(ctx, done) do
      action = settled_complete_action(ctx.goal.id, done)

      %{
        "total_cost_usd" => "1.00",
        "content" => [
          %{
            "type" => "text",
            "text" => """
            ```cympho-actions
            #{Jason.encode!(%{"actions" => [action]})}
            ```
            """
          }
        ]
      }
    end

    defp settled_alert_fixture! do
      ctx = GoalRunsFixtures.mission_company!()
      Users.ensure_default_prefs(ctx.user.id)

      for seed <- ctx.seed_issues do
        {:ok, _} = Issues.transition_issue(seed, :cancelled)
      end

      now = DateTime.utc_now() |> DateTime.truncate(:second)
      done = GoalRunsFixtures.goal_task!(ctx.company, ctx.goal, %{title: "Delivered milestone"})
      {:ok, done} = Issues.transition_issue(done, :in_progress)
      {:ok, done} = Issues.transition_issue(done, :done)

      planning =
        GoalRunsFixtures.goal_task!(ctx.company, ctx.goal, %{
          title: "Mission Planning",
          status: :todo,
          description:
            "Synthetic planning issue. Cympho re-uses this issue whenever the company is " <>
              "idle but has live mission goals — the CEO operates on it to seed the next " <>
              "initiatives. Do NOT close this issue manually; the planner will clear and " <>
              "re-use it.",
          priority: "high",
          project_id: ctx.project.id,
          origin_type: "backlog_planner",
          origin_id: ctx.company.id,
          assignee_id: ctx.ceo.id,
          assigned_role: "ceo",
          actor_type: "system",
          actor_id: nil
        })

      run =
        GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{
          planning_issue_id: planning.id,
          started_at: DateTime.add(now, -60, :second)
        })

      {:ok, checked_out} = Issues.checkout_issue(planning, ctx.ceo, :ceo)
      %{ctx: ctx, done: done, planning: planning, checked_out: checked_out, run: run}
    end
  end

  defp budget_wake!(agent_id, issue_id, reason) do
    assert {:ok, %{status: "pending"} = wake} =
             Wakes.do_wake_agent(agent_id, issue_id, reason, "system", nil, %{"source" => "test"})

    wake
  end

  defp with_budget_controller(issue, agent_id, fun) do
    assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id, input_budget_bytes: 100)

    try do
      fun.(pid)
    after
      send(pid, {:stop_orchestrator, :operator_stop})
      assert :ok = wait_until_stopped(pid)
    end
  end

  # Starts an over-budget run and, after fail_run/3 released the checkout and
  # before the budget handler runs, applies the owner's change. The handler
  # must then leave the row, its comments and a new wake alone and still set
  # the agent idle. Returns the final row.
  defp owner_change_before_budget_block(agent, issue, owner_attrs) do
    agent_id = agent.id
    {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

    assert {:ok, %Agent{status: :running}} =
             Agents.update_agent_status(agent, %{status: :running})

    prior_ids = MapSet.new(Comments.list_comments(issue.id), & &1.id)
    parent = self()
    gate = make_ref()
    company_id = issue.company_id

    with_mocks([
      {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]},
      {Cympho.Notifications.Dispatcher, [:passthrough],
       [
         notify_company_opt_in: fn
           ^company_id, "work_stopped", _build ->
             send(parent, {gate, self()})
             receive do: (^gate -> :ok)

           id, event, build ->
             :meck.passthrough([id, event, build])
         end
       ]}
    ]) do
      with_budget_controller(checked_out, agent_id, fn pid ->
        ref = Process.monitor(pid)

        wake =
          try do
            # fail_run/3 already released this checkout; the budget stop has not run yet.
            assert_receive {^gate, ^pid}, 3_000
            released = Issues.get_issue!(issue.id)
            assert released.status == :todo
            assert released.assignee_id == agent_id
            assert is_nil(released.checkout_run_id) and is_nil(released.checked_out_at)

            assert {:ok, _changed} = Issues.update_issue(released, owner_attrs)

            # Terminal cleanup cancels older wakes. This one must survive the budget handler.
            budget_wake!(agent_id, issue.id, "manual_dispatch")
          after
            send(pid, gate)
          end

        assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 3_000
        assert MapSet.new(Comments.list_comments(issue.id), & &1.id) == prior_ids
        assert Wakes.get_agent_wake!(wake.id).status == "pending"

        assert [%Run{status: "failed"} = run] =
                 Cympho.HeartbeatEngine.list_runs_for_issue(issue.id)

        assert run.log_excerpt =~ "prompt_input_budget_exceeded"
        assert Repo.get!(Agent, agent_id).status == :idle

        Issues.get_issue!(issue.id)
      end)
    end
  end

  defp registered_session(session_id, recipient_pid, opts) do
    Cympho.AdapterSessions.spawn_registered(session_id, opts, fn ->
      monitor = Process.monitor(recipient_pid)

      receive do
        {:cancel_session, ^session_id, _reason} -> :ok
        {:finish_worker, ^session_id} -> :ok
        {:DOWN, ^monitor, :process, ^recipient_pid, _reason} -> :ok
      end

      Cympho.AdapterSessions.unregister(session_id)
    end)

    session_id
  end

  # Runs one scripted MockAdapter failure and returns the persisted run
  # diagnostics, the captured log and the issue's comments.
  defp run_failing_mock_session(issue, agent_id) do
    {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        with_mocks([
          {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
        ]) do
          assert {:ok, pid} = Orchestrator.start_and_run(checked_out, agent_id)
          wait_until_stopped(pid)
        end
      end)

    assert {:ok, run} = wait_for_latest_run_status(issue.id, "failed")
    stored = "#{run.log_excerpt} #{inspect(run.run_metadata)}"
    {stored, log, Comments.list_comments(issue.id)}
  end

  defp put_company_secret(company, key, value) do
    {:ok, _secret} =
      Cympho.Secrets.create_secret(%{
        company_id: company.id,
        scope: "company",
        key: key,
        value: value
      })
  end

  defp finish_synthetic_worker(session_id) do
    worker_pid =
      wait_until(
        fn ->
          assert {:ok, pid} = Cympho.AdapterSessions.owner(session_id)
          pid
        end,
        2_000
      )

    monitor = Process.monitor(worker_pid)
    send(worker_pid, {:finish_worker, session_id})
    send(worker_pid, {:cancel_session, session_id, :fixture_worker_exit})

    receive do
      {:DOWN, ^monitor, :process, ^worker_pid, _reason} -> :ok
    after
      2_000 -> {:error, :timeout}
    end
  end

  defp wait_for_review_nudges(issue_id) do
    wait_until(fn ->
      nudges = Wakes.list_review_nudges([issue_id])
      assert nudges != []
      nudges
    end)
  end

  defp wait_until_stopped(pid) do
    wait_until(fn -> refute Process.alive?(pid) end, 3_000)
    :ok
  end

  defp wait_for_latest_run_status(issue_id, status) do
    wait_until(fn ->
      assert [%Run{status: ^status} = run] =
               Cympho.HeartbeatEngine.list_runs_for_issue(issue_id, limit: 1)

      {:ok, run}
    end)
  end

  defp wait_for_session_id(pid, session_id) do
    wait_until(fn ->
      assert %{session_id: ^session_id} = :sys.get_state(pid)
    end)

    true
  end

  defp eventually_adapter_session_registered?(session_id) do
    wait_until(fn -> assert Cympho.AdapterSessions.registered?(session_id) end)
    true
  end

  defp eventually_adapter_session_unregistered?(session_id) do
    wait_until(fn -> refute Cympho.AdapterSessions.registered?(session_id) end)
    true
  end

  # A queued task with a pending wake. With nil it belongs to no goal.
  defp goal_run_queue!(company, goal, agent_id) do
    {:ok, queued} =
      Issues.create_issue(%{
        title: "Queued task #{System.unique_integer([:positive])}",
        company_id: company.id,
        goal_id: goal && goal.id,
        status: :todo,
        assignee_id: agent_id,
        assigned_role: "engineer"
      })

    {:ok, wake} =
      Wakes.do_wake_agent(agent_id, queued.id, "manual_dispatch", "system", nil, %{
        "source" => "goal-run-test"
      })

    {queued, wake}
  end

  # MockAdapter.script/3 appends to this test-only FIFO; there is no public pop.
  # Take just this fixture's entries and let the real worker stay silent until adoption.
  defp goal_run_mock_session!(issue, agent_id) do
    key = {to_string(agent_id), to_string(issue.id)}
    [{^key, turns}] = :ets.take(:cympho_mock_adapter_scripts, key)
    :ok = MockAdapter.script(agent_id, issue.id, [:silent])

    with_mocks([
      {Cympho.Adapters, [], [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
    ]) do
      goal_run_start_and_wait!(issue, agent_id, fn pid ->
        Enum.reduce(turns, nil, fn turn, previous ->
          session_id =
            wait_until(fn ->
              id = :sys.get_state(pid).session_id
              assert not is_nil(id) and id != previous
              id
            end)

          try do
            case turn do
              %{result: result} -> send(pid, {:turn_completed, session_id, result})
              %{error: reason} -> send(pid, {:turn_ended_with_error, session_id, reason})
            end
          after
            assert :ok = finish_synthetic_worker(session_id)
          end

          session_id
        end)
      end)
    end
  after
    MockAdapter.clear(agent_id, issue.id)
  end

  defp goal_run_adapter_breaker!(issue, agent_id) do
    {:ok, checked_out} = Issues.checkout_issue(issue, agent_id)
    assert checked_out.status == :in_progress
    assert checked_out.assignee_id == agent_id

    with_mocks([
      {Cympho.Adapters, [], [resolve: fn _ -> {:error, :no_adapter_available} end]},
      {Comments, [:passthrough], []}
    ]) do
      goal_run_start_and_wait!(checked_out, agent_id)
      assert_called(Comments.cut_stored_body(:_))
    end

    released = Issues.get_issue!(issue.id)
    assert released.status == :todo
    assert is_nil(released.assignee_id)
    assert is_nil(released.checkout_run_id)
    assert is_nil(released.checked_out_at)

    reason = Repo.get!(Agent, agent_id).pause_reason

    assert Enum.any?(Comments.list_comments(issue.id), fn comment ->
             comment.author_type == "system" and comment.body == reason
           end)
  end

  defp goal_run_start_and_wait!(issue, agent_id, drive \\ fn _pid -> :ok end) do
    # Naming the issue's own checkout keeps a task whose project has a workspace runnable on Linux.
    opts = if Cympho.Adapters.LocalSandbox.required?(), do: [cwd: run_cwd(issue, nil)], else: []
    assert {:ok, pid} = Orchestrator.start_and_run(issue, agent_id, opts)

    cleanup = fn ->
      owners = Cympho.AdapterSessions.owners_for_controller(pid)

      # A unique Registry can still list a controller that has just exited.
      if Process.alive?(pid) and Orchestrator.whereis(issue.id) == pid,
        do: Orchestrator.stop(issue.id, :operator_stop)

      assert :ok = wait_until_stopped(pid)
      assert {:ok, workers} = owners
      Enum.each(workers, fn worker -> assert :ok = wait_until_stopped(worker) end)
    end

    on_exit(cleanup)

    try do
      ref = Process.monitor(pid)
      drive.(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 3_000
      assert reason in [:normal, :noproc]
      :ok
    after
      cleanup.()
    end
  end

  defp goal_run_provider_case!(company, goal, agent_id) do
    if dispatcher = Process.whereis(Orchestrator.Dispatcher) do
      on_exit(fn ->
        if Process.alive?(dispatcher) do
          :sys.resume(dispatcher)
          _ = GenServer.call(dispatcher, :state)
        end
      end)

      :ok = :sys.suspend(dispatcher)
    end

    assigned = %{assignee_id: agent_id, assigned_role: "engineer"}
    task = Cympho.GoalRunsFixtures.goal_task!(company, goal, assigned)

    queues =
      for goal_id <- [goal.id, nil] do
        attrs = Map.put(assigned, :goal_id, goal_id)
        queued = Cympho.GoalRunsFixtures.goal_task!(company, goal, attrs)
        assert queued.goal_id == goal_id

        {:ok, wake} =
          Wakes.do_wake_agent(agent_id, queued.id, "manual_dispatch", "system", nil, %{
            "source" => "goal-run-test"
          })

        {queued, wake}
      end

    assert_goal_run_provider_queues(queues, agent_id, "pending")
    {:ok, checked_out} = Issues.checkout_issue(task, agent_id)
    {checked_out, queues}
  end

  defp goal_run_provider_session!(issue, agent_id, reason, before_error \\ fn bound -> bound end) do
    MockAdapter.script(agent_id, issue.id, [:silent])

    with_mocks([
      {Cympho.Adapters, [:passthrough],
       [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]}
    ]) do
      {:ok, pid} = Orchestrator.start_and_run(issue, agent_id)

      try do
        monitor = Process.monitor(pid)

        session =
          wait_until(fn ->
            state = :sys.get_state(pid)
            assert state.session_id
            state
          end)

        {:ok, worker} = Cympho.AdapterSessions.owner(session.session_id)

        try do
          bound = Issues.get_issue!(issue.id)
          assert bound.status == :in_progress
          assert bound.assignee_id == agent_id
          assert is_binary(session.run_id)
          assert bound.checkout_run_id == session.run_id
          assert %DateTime{} = bound.checked_out_at
          agent = Repo.get!(Agent, agent_id)
          {:ok, running} = Agents.update_agent_status(agent, %{status: :running})
          assert running.status == :running
          observed = before_error.(bound)

          send(pid, {:turn_ended_with_error, session.session_id, reason})
          send(worker, {:finish_worker, session.session_id})
          assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5_000
          observed
        after
          send(worker, {:finish_worker, session.session_id})
          assert :ok = wait_until_stopped(worker)
        end
      after
        # A unique Registry can still list a controller that has just exited.
        if Process.alive?(pid) and Orchestrator.whereis(issue.id) == pid,
          do: Orchestrator.stop(issue.id, :shutdown)

        assert :ok = wait_until_stopped(pid)
      end
    end
  end

  defp assert_goal_run_provider_queues(queues, assignee_id, wake_status) do
    Enum.each(queues, fn {queued, wake} ->
      row = Issues.get_issue!(queued.id)
      assert row.status == :todo
      assert row.assignee_id == assignee_id
      assert Wakes.get_agent_wake!(wake.id).status == wake_status
    end)
  end

  defp assert_goal_run_provider_pause(issue_id, agent_id, reason, label) do
    agent = Repo.get!(Agent, agent_id)
    assert agent.status == :paused
    assert Cympho.GoalRuns.breaker_pause_kind(agent) == :provider

    assert agent.pause_reason ==
             "Provider circuit breaker paused this agent after #{label}. " <>
               "The hands-off run resumes this agent automatically; check credentials, " <>
               "quota or a backup runtime if it keeps happening."

    {agent_comments, others} =
      Enum.split_with(Comments.list_comments(issue_id), &(&1.author_type == "agent"))

    assert [%{author_id: ^agent_id, body: diagnostic}] = agent_comments
    assert diagnostic == Cympho.Adapters.Error.comment(reason, adapter: "claude_code")
    assert [%{author_type: "system", body: pause}] = others

    assert pause ==
             "Provider circuit breaker paused this agent and kept its queue and wakes " <>
               "for the hands-off run. #{agent.pause_reason}"
  end

  # Earlier failed agent runs on `issue`, one per adapter error category.
  defp goal_run_failed_runs!(agent, issue, categories) do
    for category <- categories do
      Cympho.GoalRunsFixtures.agent_run!(agent, issue, %{
        status: "failed",
        run_metadata: %{"adapter_error" => %{"category" => category}}
      })
    end
  end

  defp goal_run_parse_checkout!(task, agent_id) do
    refute goal_run_runtime_retry?(task.id)

    MockAdapter.script(agent_id, task.id, [
      %{error: {:parse_error, "missing text content"}},
      %{error: {:parse_error, "missing text content"}}
    ])

    {:ok, checked_out} = Issues.checkout_issue(task, agent_id)
    checked_out
  end

  defp goal_run_block_checkout!(company, goal, agent, attrs \\ %{}) do
    task =
      Cympho.GoalRunsFixtures.goal_task!(
        company,
        goal,
        Map.merge(%{assignee_id: agent.id, assigned_role: "engineer"}, attrs)
      )

    goal_run_failed_runs!(agent, task, ["no_output", "no_output"])
    goal_run_parse_checkout!(task, agent.id)
  end

  defp goal_run_runtime_retry?(issue_id) do
    Enum.any?(Wakes.list_issue_wakes(issue_id), &(&1.reason == "runtime_retry"))
  end

  defp goal_run_assert_released!(issue_id, agent_id) do
    reloaded = Issues.get_issue!(issue_id)
    assert reloaded.status == :todo
    assert reloaded.assignee_id == agent_id
    assert is_nil(reloaded.checkout_run_id) and is_nil(reloaded.checked_out_at)
    comments = Comments.list_comments(issue_id)
    assert Enum.any?(comments, &(&1.body =~ "released for redispatch"))
    refute Enum.any?(comments, &(&1.body =~ "Blocked after 4 failed runs in a row"))

    assert Enum.any?(Wakes.list_issue_wakes(issue_id), fn wake ->
             wake.reason == "runtime_retry" and wake.agent_id == agent_id
           end)
  end

  defp goal_run_assert_no_block_or_retry!(issue_id) do
    refute goal_run_runtime_retry?(issue_id)

    refute Enum.any?(Comments.list_comments(issue_id), fn comment ->
             comment.body =~ "Blocked after 4 failed runs in a row" or
               comment.body =~ "released for redispatch"
           end)
  end

  # The real streak SELECT has completed, outside a transaction. Mutate in the test
  # process and return its result only after the captured controller has stopped normally.
  defp goal_run_at_block_attempt!(checked_out, agent_id, at_attempt) do
    parent = self()
    tag = make_ref()
    on_exit(fn -> :telemetry.detach(tag) end)

    :ok =
      :telemetry.attach(
        tag,
        [:cympho, :repo, :query],
        fn _event, _measurements, meta, _config ->
          four_rows? =
            match?({:ok, %{columns: ["status", "run_metadata"], num_rows: 4}}, meta.result)

          if meta.source == "heartbeat_runs" and four_rows? and
               checked_out.id in (meta.cast_params || []) and
               self() == Orchestrator.whereis(checked_out.id) and
               not Repo.in_transaction?() do
            owner = Process.monitor(parent)
            send(parent, {:before_block_attempt, tag, self()})

            receive do
              {:continue_block_attempt, ^tag} -> :ok
              {:DOWN, ^owner, :process, ^parent, _reason} -> :ok
            end

            Process.demonitor(owner, [:flush])
          end
        end,
        nil
      )

    try do
      key = {to_string(agent_id), to_string(checked_out.id)}
      [{^key, turns}] = :ets.take(:cympho_mock_adapter_scripts, key)
      :ok = MockAdapter.script(agent_id, checked_out.id, [:silent])

      with_mock Cympho.Adapters, [:passthrough],
        resolve: fn %{config: config} -> {:ok, MockAdapter, config} end do
        goal_run_start_and_wait!(checked_out, agent_id, fn pid ->
          try do
            Enum.reduce(turns, nil, fn %{error: reason}, previous ->
              session_id =
                wait_until(fn ->
                  id = :sys.get_state(pid).session_id
                  assert id not in [nil, previous]
                  id
                end)

              send(pid, {:turn_ended_with_error, session_id, reason})
              assert :ok = finish_synthetic_worker(session_id)
              session_id
            end)

            assert_receive {:before_block_attempt, ^tag, ^pid}, 5_000
            send(parent, {tag, at_attempt.(pid)})
          after
            send(pid, {:continue_block_attempt, tag})
          end
        end)

        assert_received {^tag, result}
        result
      end
    after
      :telemetry.detach(tag)
      MockAdapter.clear(agent_id, checked_out.id)
    end
  end

  defp shutdown_suspend_app_dispatcher! do
    case Process.whereis(Cympho.Orchestrator.Dispatcher) do
      nil ->
        :ok

      dispatcher ->
        on_exit(fn ->
          if Process.alive?(dispatcher) do
            :sys.resume(dispatcher)
            _ = GenServer.call(dispatcher, :state)
          end
        end)

        :ok = :sys.suspend(dispatcher)
    end
  end

  defp with_shutdown_controller(checked_out, agent_id, cwd, session_id, check) do
    try do
      {:ok, pid} =
        Orchestrator.start_and_run(checked_out, agent_id, cwd: run_cwd(checked_out, cwd))

      try do
        assert wait_for_session_id(pid, session_id)
        assert eventually_adapter_session_registered?(session_id)
        check.(pid)
      after
        if Process.alive?(pid), do: GenServer.stop(pid, :shutdown)
      end
    after
      :ok = Cympho.AdapterSessions.cancel_and_wait(session_id, :shutdown, 5_000)
    end
  end

  # On Linux a local agent runs only in the issue's own checkout, so a run
  # there starts in that checkout instead of the given directory.
  defp run_cwd(issue, cwd) do
    if Cympho.Adapters.LocalSandbox.required?() do
      checkout = Cympho.Workspace.workspace_path(issue.id)
      File.mkdir_p!(checkout)
      on_exit(fn -> File.rm_rf(checkout) end)
      checkout
    else
      cwd
    end
  end

  defp shutdown_fake_workspace!(task, pw, name) do
    {:ok, handle} = Cympho.Workspaces.Drivers.Fake.acquire(%{company_id: task.company_id}, %{})
    on_exit(fn -> Cympho.Workspaces.Drivers.Fake.release(handle) end)

    {:ok, workspace} =
      Cympho.Workspaces.create_execution_workspace(%{
        name: name,
        status: "open",
        company_id: task.company_id,
        project_id: task.project_id,
        project_workspace_id: pw.id,
        source_issue_id: task.id,
        provider_type: "fake",
        provider_ref: handle.provider_ref
      })

    {workspace, handle}
  end

  defp with_shutdown_workspace_session(ctx, ordinary?, check) do
    %{company: company, agent_id: agent_id, shutdown_cwd: cwd} = ctx
    {:ok, goal} = Cympho.Goals.create_goal(%{title: "Shutdown goal", company_id: company.id})

    {:ok, project} =
      Cympho.Projects.create_project(%{name: "Env Proj", prefix: "ENVS", company_id: company.id})

    {:ok, pw} =
      Cympho.Workspaces.create_project_workspace(%{
        name: "Env PW #{System.unique_integer([:positive])}",
        company_id: company.id,
        project_id: project.id,
        default_ref: "main",
        is_primary: true,
        source_type: "local",
        cwd: cwd
      })

    goal_id = if ordinary?, do: nil, else: goal.id

    task =
      Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
        goal_id: goal_id,
        project_id: project.id,
        assignee_id: agent_id,
        assigned_role: "engineer"
      })

    assert task.goal_id == goal_id
    {workspace, handle} = shutdown_fake_workspace!(task, pw, "Workspace A")
    {:ok, task} = Issues.update_issue(task, %{execution_workspace_id: workspace.id})
    {:ok, checked_out} = Issues.checkout_issue(task, agent_id)
    session_id = "session-shutdown-successor-#{task.id}"

    with_mocks([
      {Cympho.Adapters, [], [resolve: fn _ -> {:ok, Cympho.Adapters.ClaudeCodeAdapter, %{}} end]},
      {Cympho.AgentRunner, [],
       [
         run: fn _issue, _aid, recipient_pid, opts ->
           Cympho.AdapterSessions.spawn_registered(session_id, opts, fn ->
             receive do
               {:cancel_session, ^session_id, _reason} ->
                 result = %{
                   "result" => "Stopped billed turn",
                   "usage" => %{"input_tokens" => 1_200, "output_tokens" => 300},
                   "total_cost_usd" => 0.42
                 }

                 send(recipient_pid, {:turn_completed, session_id, result})
             end
           end)

           send(recipient_pid, {:session_started, session_id})
           session_id
         end
       ]}
    ]) do
      with_shutdown_controller(checked_out, agent_id, cwd, session_id, fn pid ->
        %{issue: captured, run_id: run_id} = :sys.get_state(pid)
        assert captured.execution_workspace_id == workspace.id
        bound = Issues.get_issue!(task.id)
        assert bound.execution_workspace_id == workspace.id
        assert bound.assignee_id == agent_id
        assert bound.status == :in_progress
        assert bound.checkout_run_id == run_id
        refute is_nil(bound.checked_out_at)
        assert Repo.get!(Run, run_id).status == "running"

        # Binding stamped the row after init captured the issue. Start both controls
        # with that exact bound snapshot so neither its time nor its version can veto release.
        :sys.replace_state(pid, fn session -> %{session | issue: bound} end)
        check.(pid, bound, pw, workspace, handle)
      end)
    end
  end

  defp with_nil_run_checkout(ctx, mismatch, check) do
    with_shutdown_workspace_session(ctx, false, fn pid, bound, _pw, workspace, handle ->
      unbound = %{bound | checkout_run_id: nil}

      current =
        if mismatch == :bound do
          bound
        else
          bound |> Cympho.Issues.Issue.changeset(%{checkout_run_id: nil}) |> Repo.update!()
        end

      {snapshot, current} =
        case mismatch do
          :version ->
            {:ok, newer} = Issues.update_issue(current, %{title: "Lock version bumped"})
            assert newer.lock_version == current.lock_version + 1
            {unbound, newer}

          :time ->
            {%{unbound | checked_out_at: DateTime.add(unbound.checked_out_at, -1, :second)},
             current}

          _ ->
            {unbound, current}
        end

      same = [:id, :company_id, :status, :assignee_id, :execution_workspace_id]
      assert Map.take(snapshot, same) == Map.take(current, same)
      assert current.checkout_run_id != nil == (mismatch == :bound)
      assert current.lock_version != snapshot.lock_version == (mismatch == :version)
      assert current.checked_out_at != snapshot.checked_out_at == (mismatch == :time)
      :sys.replace_state(pid, fn session -> %{session | run_id: nil, issue: snapshot} end)

      fields = same ++ [:checkout_run_id, :checked_out_at, :lock_version]
      lifecycle = [:status, :started_at, :last_heartbeat_at, :completed_at]
      run_before = Map.take(Repo.get!(Run, bound.checkout_run_id), lifecycle)
      assert run_before.status == "running"
      assert {:ok, _} = Cympho.Workspaces.Drivers.Fake.execute(handle, "echo ok", %{})

      assert Cympho.Workspaces.get_execution_workspace!(workspace.id).provider_ref ==
               handle.provider_ref

      check.(pid, current, workspace, handle)
      assert Map.take(Issues.get_issue!(bound.id), fields) == Map.take(current, fields)
      assert Map.take(Repo.get!(Run, bound.checkout_run_id), lifecycle) == run_before
    end)
  end

  def format_unbound_cleanup_log(level, message, _time, metadata) do
    keys = [:company_id, :issue_id, :agent_id, :run_id, :component, :reason]
    [Atom.to_string(level), " ", message, " ", inspect(Map.take(Map.new(metadata), keys)), "\n"]
  end
end
