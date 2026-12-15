defmodule Cympho.Adapters.NativeStopTest do
  # How Native runs stop (Task 47d): worker and controller death, cancel at
  # every stage, the run deadline, failed submission, an AgentServer-only crash,
  # a busy conversation and the prompt budget. Every way leaves no AgentServer,
  # command or provider call behind and sends one terminal message. Provider
  # HTTP is answered by a Req.Test stub.
  use Cympho.DataCase, async: false

  import Mock

  alias Cympho.{Agents, Companies, HeartbeatEngine, Issues, Runtime, RuntimeProfiles, Secrets}
  alias Cympho.Adapters.NativeAdapter
  alias Cympho.Native.{Broker, Notebooks}

  @moduletag :capture_log

  @stub Cympho.NativeProviderStub
  @usage %{
    input_tokens: 100,
    output_tokens: 20,
    cache_creation_input_tokens: 10,
    cache_read_input_tokens: 50
  }

  setup context do
    n = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{
        name: "Native Stop #{n}",
        slug: "native-stop-#{n}"
      })

    {:ok, company} = Companies.update_native_defaults(company, context[:native_defaults] || %{})

    native =
      Map.merge(
        %{"tools" => ["files"], "helpers" => 0, "max_steps" => 20},
        context[:native] || %{}
      )

    {:ok, agent} =
      Agents.create_agent(%{
        company_id: company.id,
        name: "Native Agent #{n}",
        role: :product_manager,
        status: :idle,
        adapter: :native,
        config: Map.put(RuntimeProfiles.get("native-claude-sonnet").config, "native", native)
      })

    {:ok, issue} =
      Issues.create_issue(%{
        company_id: company.id,
        title: "Native issue #{n}",
        status: :todo,
        assignee_id: agent.id,
        assigned_role: "product_manager"
      })

    {:ok, _secret} =
      Secrets.create_secret(%{
        company_id: company.id,
        scope: "company",
        key: "ANTHROPIC_API_KEY",
        value: "sk-ant-SENTINEL-1"
      })

    {:ok, heartbeat_run} =
      HeartbeatEngine.create_run(%{
        company_id: company.id,
        agent_id: agent.id,
        issue_id: issue.id,
        adapter: "native"
      })

    {:ok, heartbeat_run} = HeartbeatEngine.start_run(heartbeat_run)

    {:ok, ctx} = Runtime.preflight(issue, agent, run_id: heartbeat_run.id)

    previous = Application.fetch_env(:cympho, :native_req_options)
    Application.put_env(:cympho, :native_req_options, plug: {Req.Test, @stub})
    Req.Test.set_req_test_to_shared()

    server_id = "native:#{company.id}:#{agent.id}:#{issue.id}"

    on_exit(fn ->
      Broker.force_stop(server_id)

      case previous do
        {:ok, value} -> Application.put_env(:cympho, :native_req_options, value)
        :error -> Application.delete_env(:cympho, :native_req_options)
      end
    end)

    %{
      company: company,
      agent: agent,
      issue: issue,
      id: server_id,
      run_id: heartbeat_run.id,
      ws: ctx.cwd,
      opts: [
        runtime_context: ctx,
        wake_context: nil,
        usage_report_to: self(),
        run_id: heartbeat_run.id
      ]
    }
  end

  # --- stub ---

  # `responder` gets the 1-based call number and the decoded request body and
  # returns `{status, body}` or `{:sleep, ms, {status, body}}`. Each request is
  # announced to the test as `{:stub_call, n, body}` before it is answered.
  defp stub!(responder) do
    test = self()
    calls = :counters.new(1, [:atomics])

    Req.Test.stub(@stub, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 100_000_000)
      body = Jason.decode!(raw)
      :counters.add(calls, 1, 1)
      n = :counters.get(calls, 1)
      send(test, {:stub_call, n, body})
      send(test, {:stub_proc, n, self()})

      {status, resp} =
        case responder.(n, body) do
          {:sleep, ms, answer} ->
            Process.sleep(ms)
            answer

          answer ->
            answer
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(resp))
    end)

    %{calls: calls}
  end

  defp calls(%{calls: calls}), do: :counters.get(calls, 1)

  defp anthropic_tool_use(name, input) do
    {200,
     message(
       [
         %{
           "type" => "tool_use",
           "id" => "toolu_#{System.unique_integer([:positive])}",
           "name" => name,
           "input" => input
         }
       ],
       "tool_use"
     )}
  end

  defp anthropic_text(text), do: {200, message([%{"type" => "text", "text" => text}], "end_turn")}

  defp message(content, stop_reason) do
    %{
      "id" => "msg_#{System.unique_integer([:positive])}",
      "type" => "message",
      "role" => "assistant",
      "model" => "claude-sonnet-5-5",
      "content" => content,
      "stop_reason" => stop_reason,
      "usage" => @usage
    }
  end

  defp first_user_text(body) do
    body["messages"]
    |> Enum.find(&(&1["role"] == "user"))
    |> Jason.encode!()
  end

  # --- helpers ---

  defp worker_pid(id) do
    [{^id, %{worker: worker}}] = :ets.lookup(:cympho_native_runs, id)
    worker
  end

  defp eventually(fun, tries \\ 60) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually(fun, tries - 1)
    end
  end

  defp running?({:ok, pid}) when is_pid(pid), do: Process.alive?(pid)
  defp running?(_other), do: false

  defp generation_gone?(id) do
    not running?(Sagents.AgentServer.fetch_pid(id)) and
      not running?(Sagents.AgentSupervisor.get_pid(id))
  end

  # The process answering stub call `n` (blocked in the stub), for `settled!/4`.
  defp stub_proc(n) do
    assert_receive {:stub_proc, ^n, pid}, 5_000
    pid
  end

  # Nothing restarts: every blocked stub call's process has exited, the stub
  # count stays at `expected` (taken before the stop) through a quiet second,
  # and there is no AgentServer or AgentSupervisor.
  defp settled!(id, stub, expected, blocked \\ []) do
    for pid <- blocked do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    end

    assert calls(stub) == expected
    Process.sleep(1_000)
    assert calls(stub) == expected
    assert generation_gone?(id)
    assert DynamicSupervisor.which_children(Cympho.Native.AgentSupervisors) == []
  end

  defp os_alive?(pid_file) do
    {_, status} =
      System.cmd("kill", ["-0", String.trim(File.read!(pid_file))], stderr_to_stdout: true)

    status == 0
  end

  # --- death ---

  test "worker death stops the generation and saves the run's usage",
       %{issue: issue, agent: agent, id: id} = c do
    stub =
      stub!(fn
        1, _body -> anthropic_tool_use("list_files", %{})
        _n, _body -> {:sleep, 10_000, anthropic_text("late")}
      end)

    _sid = NativeAdapter.run(issue, agent.id, self(), c.opts)
    assert_receive {:stub_call, 2, _}, 10_000
    blocked = stub_proc(2)

    %{server: server, sup: sup} = Broker.generation(id)
    server_ref = Process.monitor(server)
    sup_ref = Process.monitor(sup)
    test = self()

    # The usage write is held until the test sees the revoked entry still there.
    with_mock HeartbeatEngine, [:passthrough],
      record_stopped_turn_usage: fn heartbeat_run, attrs ->
        send(test, {:usage_write, self()})

        receive do
          :release -> :ok
        end

        passthrough([heartbeat_run, attrs])
      end do
      Process.exit(worker_pid(id), :kill)

      assert_receive {:DOWN, ^server_ref, :process, _, _}, 5_000
      assert_receive {:DOWN, ^sup_ref, :process, _, _}, 5_000
      assert_receive {:usage_write, writer}, 5_000
      assert [{^id, %{revoked?: true}}] = :ets.lookup(:cympho_native_runs, id)
      assert Broker.active(id) == {:error, :revoked}

      send(writer, :release)
      assert eventually(fn -> :ets.lookup(:cympho_native_runs, id) == [] end)
    end

    {:ok, run} = HeartbeatEngine.get_run(c.run_id)
    assert run.input_tokens == 160
    assert run.output_tokens == 20
    assert run.run_metadata["accounting"]["cached_input_tokens"] == 50

    settled!(id, stub, 2, [blocked])
  end

  test "controller death cancels the worker", %{issue: issue, agent: agent, id: id} = c do
    stub = stub!(fn _n, _body -> {:sleep, 10_000, anthropic_text("late")} end)
    test = self()
    opts = c.opts

    stand_in =
      spawn(fn ->
        sid = NativeAdapter.run(issue, agent.id, self(), opts)
        send(test, {:sid, sid})
        forward = fn forward -> receive(do: (msg -> send(test, msg) && forward.(forward))) end
        forward.(forward)
      end)

    assert_receive {:sid, sid}, 5_000
    assert_receive {:stub_call, 1, _}, 10_000
    blocked = stub_proc(1)

    worker = worker_pid(id)
    worker_ref = Process.monitor(worker)
    :erlang.trace(worker, true, [:receive])

    Process.exit(stand_in, :kill)

    assert_receive {:trace, ^worker, :receive, {:cancel_session, ^sid, :owner_down}}, 5_000
    assert_receive {:DOWN, ^worker_ref, :process, _, _}, 5_000
    assert generation_gone?(id)
    settled!(id, stub, 1, [blocked])
  end

  # --- cancel ---

  test "cancel during startup ends after the delayed start returned",
       %{issue: issue, agent: agent, id: id} = c do
    stub = stub!(fn _n, _body -> anthropic_text("never") end)
    test = self()

    with_mock Sagents.AgentSupervisor, [:passthrough],
      start_link_sync: fn start_opts ->
        send(test, :start_entered)
        Process.sleep(1_500)
        result = passthrough([start_opts])
        send(test, :start_returned)
        result
      end do
      sid = NativeAdapter.run(issue, agent.id, self(), c.opts)
      assert_receive {:session_started, ^sid}, 5_000
      assert_receive :start_entered, 10_000

      Process.sleep(200)
      :ok = Cympho.AdapterSessions.cancel(sid, :test)

      assert_receive {:turn_ended_with_error, ^sid, {:cancelled, _}}, 10_000
      assert_received :start_returned
      refute_received {:turn_ended_with_error, ^sid, _}
      refute_received {:turn_ended_with_error, ^sid, _, _}
    end

    assert DynamicSupervisor.which_children(Cympho.Native.AgentSupervisors) == []
    refute match?({:ok, _}, Sagents.AgentServer.fetch_pid(id))
    assert calls(stub) == 0
  end

  @tag native: %{"helpers" => 1}
  test "cancel during a helper", %{issue: issue, agent: agent, id: id} = c do
    stub =
      stub!(fn _n, body ->
        if first_user_text(body) =~ "HELPER-JOB",
          do: {:sleep, 10_000, anthropic_text("late")},
          else:
            anthropic_tool_use("task", %{
              "task_name" => "general-purpose",
              "instructions" => "HELPER-JOB check"
            })
      end)

    sid = NativeAdapter.run(issue, agent.id, self(), c.opts)
    assert_receive {:stub_call, 2, helper_body}, 10_000
    assert first_user_text(helper_body) =~ "HELPER-JOB"
    blocked = stub_proc(2)

    :ok = Cympho.AdapterSessions.cancel(sid, :test)

    assert_receive {:turn_ended_with_error, ^sid, {:cancelled, :test},
                    %{"usage" => %{"output_tokens" => 20}}},
                   10_000

    refute_received {:turn_ended_with_error, ^sid, _}
    settled!(id, stub, 2, [blocked])
    refute_received {:turn_ended_with_error, ^sid, _, _}
  end

  @tag native: %{"tools" => ["files", "commands"]}
  test "cancel during a command", %{issue: issue, agent: agent, id: id} = c do
    pid_file = Path.join(c.ws, "pid.txt")

    stub =
      stub!(fn
        1, _body ->
          anthropic_tool_use("run_command", %{"command" => "echo $$ > pid.txt; exec sleep 5"})

        _n, _body ->
          anthropic_text("All done.")
      end)

    sid = NativeAdapter.run(issue, agent.id, self(), c.opts)

    assert eventually(fn ->
             match?({:ok, text} when text != "", File.read(pid_file)) and
               String.ends_with?(File.read!(pid_file), "\n")
           end)

    # $$ is a host PID only on macOS; on Linux the sandbox has its own PID namespace.
    darwin? = :os.type() == {:unix, :darwin}
    if darwin?, do: assert(os_alive?(pid_file))
    expected = calls(stub)
    :ok = Cympho.AdapterSessions.cancel(sid, :test)

    assert_receive {:turn_ended_with_error, ^sid, {:cancelled, :test}, %{"usage" => _}}, 10_000
    if darwin?, do: refute(os_alive?(pid_file))
    settled!(id, stub, expected)
    refute_received {:turn_ended_with_error, ^sid, _}
    refute_received {:turn_ended_with_error, ^sid, _, _}
  end

  @tag native: %{"tools" => ["files", "commands"]}
  test "a Broker restart during command cleanup waits for the runner",
       %{issue: issue, agent: agent} = c do
    pid_file = Path.join(c.ws, "pid.txt")

    stub!(fn
      1, _body ->
        anthropic_tool_use("run_command", %{"command" => "echo $$ > pid.txt; exec sleep 30"})

      _n, _body ->
        anthropic_text("All done.")
    end)

    test = self()

    with_mock Cympho.PortKiller, [:passthrough],
      close_and_await: fn port ->
        send(test, {:reaping, self()})

        receive do
          :go -> passthrough([port])
        end
      end do
      sid = NativeAdapter.run(issue, agent.id, self(), c.opts)

      assert eventually(fn ->
               match?({:ok, text} when text != "", File.read(pid_file)) and
                 String.ends_with?(File.read!(pid_file), "\n")
             end)

      Process.exit(Process.whereis(Broker), :kill)
      assert_receive {:reaping, reaper}, 5_000

      refute_receive {:turn_ended_with_error, ^sid, _, _}, 1_000
      refute_received {:turn_ended_with_error, ^sid, _}

      send(reaper, :go)

      assert_receive {:turn_ended_with_error, ^sid,
                      {:native_failure, :unknown, "The Native agent stopped unexpectedly: exit."},
                      _usage},
                     10_000
    end
  end

  test "a cancelled run's late start leaves a new run's tree after a Broker restart",
       %{issue: issue, agent: agent, id: id} = c do
    stub!(fn _n, _body -> anthropic_text("never") end)
    test = self()

    with_mock Cympho.Native.Server, [:passthrough],
      start_run: fn _run, _worker, _owner ->
        send(test, {:starting, self()})
        # A failed assertion never sends :go; the test's exit releases the start.
        ref = Process.monitor(test)

        receive do
          :go -> {:error, :revoked}
          {:DOWN, ^ref, :process, _, _} -> {:error, :revoked}
        end
      end do
      sid = NativeAdapter.run(issue, agent.id, self(), c.opts)
      assert_receive {:starting, starter}, 10_000
      run_b = Broker.run(id)

      :ok = Cympho.AdapterSessions.cancel(sid, :test)
      assert eventually(fn -> Broker.active(id) == {:error, :revoked} end)
      # Past the cancel grace, so the worker waits on the start task.
      Process.sleep(1_500)

      old_broker = Process.whereis(Broker)
      Process.exit(old_broker, :kill)

      fake_worker = spawn(fn -> Process.sleep(:infinity) end)
      fake_sup = spawn(fn -> Process.sleep(:infinity) end)
      fake_server = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Enum.each([fake_worker, fake_sup, fake_server], &Process.exit(&1, :kill)) end)

      assert eventually(fn ->
               pid = Process.whereis(Broker)

               is_pid(pid) and pid != old_broker and
                 match?({:ok, _}, Broker.open(run_b, fake_worker))
             end)

      %{owner: owner_b} = Broker.run(id)
      on_exit(fn -> Broker.close(id, owner_b) end)

      :ok =
        Broker.put_generation(id, owner_b, %{
          sup: fake_sup,
          server: fake_server,
          server_fingerprint: "x"
        })

      send(starter, :go)

      assert_receive {:turn_ended_with_error, ^sid, {:cancelled, :test}}, 10_000
      assert Process.alive?(fake_sup)
      assert Process.alive?(fake_server)
    end
  end

  test "a failed billed turn sends its error before the usage write finishes",
       %{issue: issue, agent: agent} = c do
    stub!(fn
      1, _body ->
        anthropic_tool_use("list_files", %{})

      _n, _body ->
        {400,
         %{
           "type" => "error",
           "error" => %{"type" => "invalid_request_error", "message" => "bad request"}
         }}
    end)

    test = self()

    with_mock HeartbeatEngine, [:passthrough],
      record_stopped_turn_usage: fn heartbeat_run, attrs ->
        send(test, {:persisting, self()})

        receive do
          :go -> passthrough([heartbeat_run, attrs])
        end
      end do
      sid = NativeAdapter.run(issue, agent.id, self(), c.opts)

      assert_receive {:turn_ended_with_error, ^sid, _reason, %{"usage" => _}}, 10_000
      assert_receive {:persisting, writer}, 5_000
      send(writer, :go)

      assert eventually(fn ->
               match?({:ok, %{output_tokens: 20}}, HeartbeatEngine.get_run(c.run_id))
             end)
    end
  end

  @tag native: %{"todos" => true, "max_steps" => 20}
  test "the step limit waits for the newest to-do publication",
       %{issue: issue, agent: agent} = c do
    stub!(fn
      1, _body ->
        anthropic_tool_use("write_todos", %{
          "merge" => false,
          "todos" => [%{"id" => 1, "content" => "Plan", "status" => "in_progress"}]
        })

      11, _body ->
        anthropic_tool_use("write_todos", %{
          "merge" => false,
          "todos" => [
            %{"id" => 1, "content" => "Plan", "status" => "completed"},
            %{"id" => 2, "content" => "Ship", "status" => "pending"}
          ]
        })

      _n, _body ->
        anthropic_tool_use("list_files", %{})
    end)

    test = self()

    with_mock Cympho.Native.Todos, [:passthrough],
      publish: fn issue_id, todos, secrets ->
        send(test, {:publishing, self()})

        receive do
          :go -> passthrough([issue_id, todos, secrets])
        end
      end do
      sid = NativeAdapter.run(issue, agent.id, self(), c.opts)
      assert_receive {:publishing, first}, 10_000
      assert_receive {:stub_call, 20, _}, 30_000
      refute_receive {:turn_ended_with_error, ^sid, _, _}, 500

      send(first, :go)

      release = fn release ->
        receive do
          {:publishing, pid} ->
            send(pid, :go)
            release.(release)

          {:turn_ended_with_error, ^sid, reason, _usage} ->
            reason
        after
          30_000 -> flunk("no terminal message")
        end
      end

      assert release.(release) == Cympho.Native.Failures.step_limit()
    end

    {:ok, doc} = Cympho.Documents.get_document_by_key(issue.id, "native-todos")
    assert doc.body == "- [x] Plan\n- [ ] Ship"
  end

  # --- deadline ---

  @tag native_defaults: %{"timeout_sec" => 60}
  test "the run deadline stops a waiting run", %{issue: issue, agent: agent, id: id} = c do
    stub = stub!(fn _n, _body -> {:sleep, 5_000, anthropic_text("late")} end)
    opts = Keyword.put(c.opts, :started_at, System.monotonic_time(:millisecond) - 59_000)

    sid = NativeAdapter.run(issue, agent.id, self(), opts)
    assert_receive {:session_started, ^sid}, 5_000

    assert_receive {:turn_ended_with_error, ^sid,
                    {:native_failure, :timeout, "Native agent did not finish within 60 seconds."}},
                   3_000

    assert generation_gone?(id)
    assert calls(stub) == 1
  end

  @tag native_defaults: %{"timeout_sec" => 60}
  test "an expired deadline ends the run before submission",
       %{issue: issue, agent: agent} = c do
    stub = stub!(fn _n, _body -> anthropic_text("never") end)
    opts = Keyword.put(c.opts, :started_at, System.monotonic_time(:millisecond) - 61_000)

    sid = NativeAdapter.run(issue, agent.id, self(), opts)

    assert_receive {:turn_ended_with_error, ^sid,
                    {:native_failure, :timeout, "Native agent did not finish within 60 seconds."}},
                   5_000

    assert calls(stub) == 0
  end

  # --- failed submission and AgentServer-only crash ---

  test "a failed submission ends the run", %{issue: issue, agent: agent} = c do
    stub = stub!(fn _n, _body -> anthropic_text("never") end)

    with_mock Sagents.AgentServer, [:passthrough],
      add_message: fn _id, _message -> {:error, :not_running} end do
      sid = NativeAdapter.run(issue, agent.id, self(), c.opts)

      assert_receive {:turn_ended_with_error, ^sid,
                      {:native_failure, :unknown,
                       "The Native agent stopped unexpectedly: could not start."}},
                     10_000
    end

    assert calls(stub) == 0
  end

  test "an AgentServer-only crash ends the run", %{issue: issue, agent: agent, id: id} = c do
    stub = stub!(fn _n, _body -> {:sleep, 10_000, anthropic_text("late")} end)

    sid = NativeAdapter.run(issue, agent.id, self(), c.opts)
    assert_receive {:stub_call, 1, _}, 10_000
    blocked = stub_proc(1)

    %{server: server} = Broker.generation(id)
    Process.exit(server, :kill)

    assert_receive {:turn_ended_with_error, ^sid,
                    {:native_failure, :unknown, "The Native agent stopped unexpectedly: exit."}},
                   5_000

    refute match?({:ok, _}, Sagents.AgentSupervisor.get_pid(id))
    settled!(id, stub, 1, [blocked])
  end

  # --- busy and prompt budget ---

  test "a second run on a busy conversation is refused", %{issue: issue, agent: agent} = c do
    stub!(fn _n, _body -> {:sleep, 1_500, anthropic_text("All done.")} end)

    sid1 = NativeAdapter.run(issue, agent.id, self(), c.opts)
    assert_receive {:stub_call, 1, _}, 10_000

    sid2 = NativeAdapter.run(issue, agent.id, self(), c.opts)

    assert_receive {:turn_ended_with_error, ^sid2,
                    {:native_failure, :unknown, "The Native agent stopped unexpectedly: busy."}},
                   5_000

    assert_receive {:turn_completed, ^sid1, %{"result" => "All done."}}, 10_000
  end

  describe "prompt budget" do
    setup %{company: company, agent: agent} do
      previous = Application.fetch_env(:cympho, :prompt_input_budget_bytes)
      Application.put_env(:cympho, :prompt_input_budget_bytes, 30_000)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:cympho, :prompt_input_budget_bytes, value)
          :error -> Application.delete_env(:cympho, :prompt_input_budget_bytes)
        end
      end)

      notes = String.duplicate("NOTE-LINE ", 4_000)
      {:ok, _} = Notebooks.put_notes(company.id, agent.id, "agent", notes, [])
      :ok
    end

    test "an oversized notebook is left out", %{issue: issue, agent: agent} = c do
      stub!(fn _n, _body -> anthropic_text("All done.") end)

      sid = NativeAdapter.run(issue, agent.id, self(), c.opts)
      assert_receive {:stub_call, 1, body}, 10_000
      assert_receive {:turn_completed, ^sid, _}, 10_000

      system = Jason.encode!(body["system"])
      assert system =~ "Agent notebook omitted: it does not fit the prompt budget."
      refute system =~ "NOTE-LINE"
    end

    test "a prompt over budget without the notebook ends the run",
         %{issue: issue, agent: agent} = c do
      stub = stub!(fn _n, _body -> anthropic_text("never") end)
      File.write!(Path.join(c.ws, "AGENTS.md"), String.duplicate("a", 40_000))

      sid = NativeAdapter.run(issue, agent.id, self(), c.opts)

      assert_receive {:turn_ended_with_error, ^sid, {:prompt_input_budget_exceeded, _}}, 10_000
      assert calls(stub) == 0
    end
  end
end
