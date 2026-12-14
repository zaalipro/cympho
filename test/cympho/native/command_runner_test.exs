defmodule Cympho.Native.CommandRunnerTest do
  use ExUnit.Case, async: false

  import Mock

  alias Cympho.Native.{Broker, CommandRunner, Defaults, Options, Run, Usage}
  alias Cympho.RuntimeAdmission

  @opts [os_type: {:unix, :darwin}, app_env: :test]

  setup do
    n = System.unique_integer([:positive])
    ws = Path.join(System.tmp_dir!(), "cympho-command-runner-#{n}")
    File.mkdir_p!(ws)
    server = limiter(max_total_runs: 1, max_local_runs: 1, memory_check?: false)

    run = %Run{
      company_id: "c",
      agent_id: "a",
      issue_id: "i-#{n}",
      session_id: make_ref(),
      issue: %{id: "i-#{n}"},
      context: nil,
      workspace: ws,
      read_only?: false,
      options: Options.defaults(),
      defaults: %{Defaults.effective(nil) | command_timeout_sec: 5, command_output_chars: 2000},
      sandbox?: false,
      env: %{"OPENAI_API_KEY" => "sk-secret", "PLAIN" => "ok", "HOME" => "/root"},
      secret_keys: [],
      secrets: ["sk-secret"],
      admission: server,
      usage: Usage.new(),
      helpers: :ets.new(:native_helpers, [:set, :public]),
      deadline_at: System.monotonic_time(:millisecond) + 600_000,
      recipient: self(),
      worker: self()
    }

    {:ok, owner} = Broker.open(run, self())
    run = %{run | owner: owner}
    id = Run.server_id(run)
    pid_file = Path.join(ws, "pid.txt")

    on_exit(fn ->
      # Step 7: no runner is left in the Broker entry and no command process survives.
      eventually(fn -> Broker.stop_runners(id, owner) == [] end)
      if pid_written?(pid_file), do: eventually(fn -> gone?(pid_file) end)
      Broker.close(id, owner)
      File.rm_rf!(ws)
    end)

    %{run: run, id: id, owner: owner, server: server, ws: ws, pid_file: pid_file}
  end

  defp exec(run, cmd, opts \\ @opts), do: CommandRunner.run(run, %{"command" => cmd}, opts)

  describe "results" do
    test "exit codes and empty stdin", %{run: run} do
      assert exec(run, "echo hi") == {:ok, "Exit code: 0\nhi\n"}
      assert exec(run, "exit 3") == {:ok, "Exit code: 3\n"}
      assert exec(run, ~s(printf '%s\\n' "$#")) == {:ok, "Exit code: 0\n0\n"}

      started = System.monotonic_time(:millisecond)
      assert {:ok, "Exit code: 0\n" <> _} = exec(run, "cat")
      assert System.monotonic_time(:millisecond) - started < 3_000
    end

    test "secrets are stripped from the env and the output", %{run: run} do
      assert {:ok, out} = exec(run, "env")
      assert out =~ "PLAIN=ok"
      refute out =~ "OPENAI_API_KEY"
      refute out =~ "sk-secret"

      assert {:ok, out} = exec(run, "echo sk-secret")
      refute out =~ "sk-secret"

      assert CommandRunner.command_env(run) == %{"PLAIN" => "ok"}
    end

    test "a timed-out command returns its partial output", %{run: run} do
      assert {:error, "Command timed out after 1 seconds. Partial output follows.\n" <> _} =
               CommandRunner.run(run, %{"command" => "sleep 3", "timeout_sec" => 1}, @opts)
    end

    test "long output is shortened", %{run: run} do
      assert {:ok, out} = exec(run, "head -c 5000 /dev/zero | tr '\\0' 'a'")
      assert out =~ "characters omitted"

      assert {:ok, out} =
               exec(
                 run,
                 "head -c 20000 /dev/zero | tr '\\0' 'a'; echo sk-secret; head -c 20000 /dev/zero | tr '\\0' 'a'"
               )

      assert out =~ "output truncated;"
      refute out =~ "sk-"
      refute out =~ "secret"
    end

    test "truncated output keeps whole lines, redacted, and drops edge fragments",
         %{run: run, ws: ws} do
      # The kept windows are the first and last 8000 bytes; a sk-secret straddles each edge.
      head = "HEAD sk-secret keep\n" <> String.duplicate("a", 7976) <> "sk-secret\n"
      tail = "sk-secret" <> String.duplicate("z", 7974) <> "\nTAIL sk-secret keep\n"
      body = head <> String.duplicate("m", 20_000) <> "\n" <> tail
      File.write!(Path.join(ws, "out.txt"), body)

      assert exec(run, "cat out.txt") ==
               {:ok,
                "Exit code: 0\nHEAD [REDACTED] keep\n" <>
                  "\n[... output truncated; #{byte_size(body)} bytes in total ...]\n" <>
                  "TAIL [REDACTED] keep\n"}
    end
  end

  describe "refusals" do
    test "no sandbox on Linux or in prod", %{run: run, ws: ws} do
      assert exec(run, "touch ran.txt", os_type: {:unix, :linux}, app_env: :test) ==
               {:error, "The command sandbox is unavailable on this server."}

      assert exec(run, "touch ran.txt", os_type: {:unix, :darwin}, app_env: :prod) ==
               {:error, "The command sandbox is unavailable on this server."}

      refute File.exists?(Path.join(ws, "ran.txt"))
    end

    test "a revoked run runs nothing", %{run: run, id: id, owner: owner, ws: ws} do
      :ok = Broker.revoke(id, owner)
      assert exec(run, "touch ran.txt") == {:error, "The run was stopped; no command was run."}
      refute File.exists?(Path.join(ws, "ran.txt"))
    end

    test "read-only and blank commands", %{run: run} do
      assert exec(%{run | read_only?: true}, "echo hi") ==
               {:error, "The workspace is read-only in planning and ask mode."}

      assert exec(run, "   ") == {:error, "command must not be empty."}
    end
  end

  describe "output ceiling" do
    test "exactly the ceiling passes", %{run: run} do
      assert {:ok, "Exit code: 0\n" <> out} = exec(run, "head -c 8000000 /dev/zero")
      refute out =~ "[output stopped at 8000000 bytes]"
    end

    test "one byte over the ceiling stops the command", %{run: run} do
      assert {:error,
              "Command stopped: its output passed 8000000 bytes. Partial output follows.\n" <>
                rest} = exec(run, "head -c 8000001 /dev/zero")

      assert String.ends_with?(rest, "\n[output stopped at 8000000 bytes]")
    end

    test "an endless flood is stopped and reaped", %{run: run, pid_file: pid_file} do
      started = System.monotonic_time(:millisecond)

      assert {:error,
              "Command stopped: its output passed 8000000 bytes. Partial output follows.\n" <>
                rest} = exec(run, "echo $$ > pid.txt; exec yes")

      assert String.ends_with?(rest, "\n[output stopped at 8000000 bytes]")
      assert System.monotonic_time(:millisecond) - started < 10_000
      eventually(fn -> gone?(pid_file) end)
    end
  end

  describe "stops and cleanup" do
    test "a stop during a command stops it", %{run: run, id: id, owner: owner, pid_file: pid_file} do
      task = Task.async(fn -> exec(run, "echo $$ > pid.txt; exec sleep 5") end)
      eventually(fn -> pid_written?(pid_file) and Broker.stop_runners(id, owner) != [] end)

      assert Task.await(task, 5_000) == {:error, "The run was stopped; the command was stopped."}
      eventually(fn -> gone?(pid_file) end)
    end

    test "a stop while waiting for the run lock runs nothing", ctx do
      %{run: run, id: id, owner: owner, ws: ws} = ctx
      holder = hold_lock(run)

      task = Task.async(fn -> exec(run, "touch ran.txt") end)
      eventually(fn -> Broker.stop_runners(id, owner) != [] end)

      assert Task.await(task, 1_000) == {:error, "The run was stopped; no command was run."}
      assert Process.alive?(holder)
      refute File.exists?(Path.join(ws, "ran.txt"))
      send(holder, :release)
    end

    test "a revocation while waiting for the run lock runs nothing", ctx do
      %{run: run, id: id, owner: owner, ws: ws} = ctx
      holder = hold_lock(run)

      task = Task.async(fn -> exec(run, "touch ran.txt") end)
      eventually(fn -> runners(id) != [] end)
      :ok = Broker.revoke(id, owner)
      send(holder, :release)

      assert Task.await(task, 2_000) == {:error, "The run was stopped; no command was run."}
      refute File.exists?(Path.join(ws, "ran.txt"))
    end

    test "a failed start acknowledgement stops the command", %{run: run, pid_file: pid_file} do
      with_mock RuntimeAdmission, [:passthrough],
        local_process_started: fn _token, _server, _timeout -> {:error, :claim_not_found} end do
        assert exec(run, "echo $$ > pid.txt; exec sleep 30") ==
                 {:error, "The command slot was lost before the command started; it was stopped."}
      end

      if pid_written?(pid_file), do: eventually(fn -> gone?(pid_file) end)
    end

    test "a runner exception after the port opened reaps the port", ctx do
      %{run: run, pid_file: pid_file, server: server} = ctx

      with_mock RuntimeAdmission, [:passthrough],
        local_process_started: fn _token, _server, _timeout -> raise RuntimeError, "boom" end do
        assert exec(run, "echo $$ > pid.txt; exec sleep 30") ==
                 {:error, "The command runner stopped unexpectedly."}
      end

      if pid_written?(pid_file), do: eventually(fn -> gone?(pid_file) end)
      eventually(fn -> RuntimeAdmission.snapshot(server).local_running == 0 end)
    end

    test "a stalled start acknowledgement is bounded", %{run: run, pid_file: pid_file} do
      fake_server = start_supervised!(__MODULE__.StalledAdmission)
      started = System.monotonic_time(:millisecond)

      assert exec(
               %{run | admission: fake_server},
               "echo $$ > pid.txt; exec sleep 30",
               @opts ++ [ack_timeout_ms: 200]
             ) ==
               {:error, "The command slot was lost before the command started; it was stopped."}

      assert System.monotonic_time(:millisecond) - started < 2_000
      if pid_written?(pid_file), do: eventually(fn -> gone?(pid_file) end)
    end

    test "a stalled start acknowledgement ends at the command timeout", ctx do
      %{run: run, pid_file: pid_file} = ctx
      fake_server = start_supervised!(__MODULE__.StalledAdmission)
      started = System.monotonic_time(:millisecond)

      assert {:error, "Command timed out after 1 seconds." <> _} =
               CommandRunner.run(
                 %{run | admission: fake_server},
                 %{"command" => "echo $$ > pid.txt; exec sleep 30", "timeout_sec" => 1},
                 @opts
               )

      assert System.monotonic_time(:millisecond) - started < 2_500
      if pid_written?(pid_file), do: eventually(fn -> gone?(pid_file) end)
    end

    test "the admission server's death stops the command", ctx do
      %{run: run, server: server, pid_file: pid_file} = ctx
      task = Task.async(fn -> exec(run, "echo $$ > pid.txt; exec sleep 5") end)

      eventually(fn ->
        RuntimeAdmission.snapshot(server).local_running == 1 and pid_written?(pid_file)
      end)

      Process.exit(GenServer.whereis(server), :kill)

      assert Task.await(task, 2_000) ==
               {:error, "The command slot was lost; the command was stopped."}

      eventually(fn -> gone?(pid_file) end)
    end
  end

  describe "no slot" do
    test "a command waiting for its run lock holds no slot", %{run: run} do
      server =
        limiter(
          max_total_runs: 2,
          max_local_runs: 2,
          memory_check?: true,
          sampler: fn ->
            {:ok, %{available_bytes: 64_000_000_000, total_bytes: 64_000_000_000, source: :host}}
          end
        )

      run = %{run | admission: server}
      holder = hold_lock(run)
      task = Task.async(fn -> exec(run, "echo hi") end)
      eventually(fn -> runners(Run.server_id(run)) != [] end)

      assert RuntimeAdmission.snapshot(server).local_running == 0

      assert {:ok, token} =
               Task.async(fn -> RuntimeAdmission.checkout_command(server) end) |> Task.await()

      RuntimeAdmission.release(token, server)

      send(holder, :release)
      assert Task.await(task, 3_000) == {:ok, "Exit code: 0\nhi\n"}
    end

    test "an unavailable admission server ends the runner", %{run: run, server: server} do
      :sys.suspend(server)
      task = Task.async(fn -> exec(run, "echo hi", @opts ++ [admission_wait_ms: 30_000]) end)

      assert Task.await(task, 7_000) ==
               {:error, "Command admission is unavailable; no command was run."}

      :sys.resume(server)
      eventually(fn -> RuntimeAdmission.snapshot(server).local_running == 0 end)

      assert {:ok, token} =
               Task.async(fn -> RuntimeAdmission.checkout_command(server) end) |> Task.await()

      RuntimeAdmission.release(token, server)
    end

    test "a full limiter refuses within the wait", %{run: run, server: server} do
      holder = hold_slot(server)

      no_slot =
        {:error, "No local command slot became available within 300 seconds; no command was run."}

      assert exec(run, "echo hi", @opts ++ [admission_wait_ms: 50, retry_ms: 10]) == no_slot

      started = System.monotonic_time(:millisecond)
      assert exec(run, "echo hi", @opts ++ [retry_ms: 1_000, admission_wait_ms: 50]) == no_slot
      assert System.monotonic_time(:millisecond) - started < 500

      assert RuntimeAdmission.snapshot(server).local_running == 1
      send(holder, :release)
    end
  end

  defmodule StalledAdmission do
    @moduledoc false
    use GenServer

    def start_link(_arg), do: GenServer.start_link(__MODULE__, nil)
    @impl true
    def init(nil), do: {:ok, nil}
    @impl true
    def handle_call({:checkout, :local_command}, _from, s), do: {:reply, {:ok, make_ref()}, s}
    def handle_call({:release, _token}, _from, s), do: {:reply, :ok, s}
    def handle_call({:local_process_started, _token}, _from, s), do: {:noreply, s}
  end

  defp limiter(opts) do
    spec =
      Supervisor.child_spec(
        {RuntimeAdmission, Keyword.put(opts, :name, nil)},
        id: {RuntimeAdmission, make_ref()}
      )

    start_supervised!(spec)
  end

  defp hold_lock(run) do
    parent = self()

    holder =
      spawn(fn ->
        Run.with_lock(run, fn ->
          send(parent, {:locked, self()})

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive {:locked, ^holder}, 1_000
    holder
  end

  defp hold_slot(server) do
    parent = self()

    holder =
      spawn(fn ->
        {:ok, _token} = RuntimeAdmission.checkout_command(server)
        send(parent, {:slot, self()})

        receive do
          :release -> :ok
        end
      end)

    assert_receive {:slot, ^holder}, 1_000
    holder
  end

  # Runner pids in the Broker entry, read without sending them a stop.
  defp runners(id) do
    case :ets.lookup(:cympho_native_runs, id) do
      [{^id, %{runners: runners}}] -> MapSet.to_list(runners)
      [] -> []
    end
  end

  defp eventually(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 3_000

    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met within 3 seconds")

      true ->
        Process.sleep(20)
        eventually(fun, deadline)
    end
  end

  defp pid_written?(pid_file) do
    case File.read(pid_file) do
      {:ok, text} -> String.trim(text) != ""
      _missing -> false
    end
  end

  defp gone?(pid_file) do
    {_, status} =
      System.cmd("kill", ["-0", String.trim(File.read!(pid_file))], stderr_to_stdout: true)

    status != 0
  end
end
