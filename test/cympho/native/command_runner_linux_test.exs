defmodule Cympho.Native.CommandRunnerLinuxTest do
  use ExUnit.Case, async: false

  import Mock

  alias Cympho.LocalSandboxFixture
  alias Cympho.Native.{Broker, CommandRunner, Defaults, Options, Run, Usage}
  alias Cympho.RuntimeAdmission

  @moduletag skip: if(:os.type() == {:unix, :linux}, do: false, else: "needs Linux bubblewrap")

  @no_sandbox {:error, "The command sandbox is unavailable on this server."}

  setup do
    server = limiter(max_total_runs: 1, max_local_runs: 1, memory_check?: false)
    %{server: server}
  end

  # A run for issue `id` whose context and workspace point at `ws`, with its own Broker entry.
  defp start_run(server, id, ws) do
    ctx = %Cympho.RuntimeContext{
      issue_id: id,
      agent_id: "a",
      company_id: "c",
      adapter: Cympho.Adapters.NativeAdapter,
      adapter_config: %{},
      cwd: ws
    }

    run = %Run{
      company_id: "c",
      agent_id: "a",
      issue_id: id,
      session_id: make_ref(),
      issue: %{id: id},
      context: ctx,
      workspace: ws,
      read_only?: false,
      options: Options.defaults(),
      defaults: %{Defaults.effective(nil) | command_timeout_sec: 10},
      sandbox?: true,
      env: %{"PLAIN" => "ok"},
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
    on_exit(fn -> Broker.close(Run.server_id(run), owner) end)
    run
  end

  defp exec(run, cmd), do: CommandRunner.run(run, %{"command" => cmd}, [])

  defp no_local_run?(server), do: RuntimeAdmission.snapshot(server).local_running == 0

  test "commands run in the bubblewrap sandbox", %{server: server} do
    id = Ecto.UUID.generate()
    ws = LocalSandboxFixture.bound_workspace!(id)
    run = start_run(server, id, ws)

    assert exec(run, "echo hi") == {:ok, "Exit code: 0\nhi\n"}
    assert no_local_run?(server)

    started = System.monotonic_time(:millisecond)
    assert {:ok, "Exit code: 0\n" <> _} = exec(run, "cat")
    assert System.monotonic_time(:millisecond) - started < 3_000
    assert no_local_run?(server)

    # HOME lives inside the sandbox; the host side is this launch's run_dir/home.
    test_pid = self()

    with_mock Cympho.Adapters.LocalSandbox, [:passthrough],
      prepare: fn request ->
        result = :meck.passthrough([request])
        with {:ok, launch} <- result, do: send(test_pid, {:run_dir, launch.run_dir})
        result
      end do
      assert {:ok, "Exit code: 0\n" <> out} =
               exec(run, ~s(test -d "$HOME" && touch "$HOME/marker" && echo "$HOME"))

      assert String.trim(out) == "/home/cympho"
    end

    assert_received {:run_dir, run_dir}
    refute File.exists?(run_dir)
    assert no_local_run?(server)

    assert {:error,
            "Command stopped: its output passed 8000000 bytes. Partial output follows.\n" <>
              rest} = exec(run, "head -c 9000000 /dev/zero")

    assert String.ends_with?(rest, "\n[output stopped at 8000000 bytes]")
    assert no_local_run?(server)
  end

  test "another issue's checkout is refused", %{server: server} do
    id = Ecto.UUID.generate()
    other = Ecto.UUID.generate()
    LocalSandboxFixture.bound_workspace!(id)
    other_ws = LocalSandboxFixture.bound_workspace!(other)
    run = start_run(server, id, Cympho.Workspace.workspace_path(other))

    assert exec(run, "touch ran.txt") ==
             {:error,
              "The issue workspace is not this issue's managed checkout; no command was run."}

    refute File.exists?(Path.join(other_ws, "ran.txt"))
    assert no_local_run?(server)
  end

  test "sandbox failures are reported as unavailable", %{server: server} do
    id = Ecto.UUID.generate()
    ws = LocalSandboxFixture.bound_workspace!(id)
    run = start_run(server, id, ws)

    with_mock Cympho.Adapters.Bubblewrap, [:passthrough],
      binary: fn -> "/nonexistent/bwrap" end do
      assert exec(run, "echo hi") == @no_sandbox
    end

    with_mock Cympho.Adapters.LocalSandbox, [:passthrough],
      setup_failure?: fn _output, _code -> true end do
      assert exec(run, "exit 1") == @no_sandbox
    end

    assert no_local_run?(server)
  end

  defp limiter(opts) do
    spec =
      Supervisor.child_spec(
        {RuntimeAdmission, Keyword.put(opts, :name, nil)},
        id: {RuntimeAdmission, make_ref()}
      )

    start_supervised!(spec)
  end
end
