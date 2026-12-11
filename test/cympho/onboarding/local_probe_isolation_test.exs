defmodule Cympho.Onboarding.LocalProbeIsolationTest do
  use ExUnit.Case, async: false

  import Mock

  alias Cympho.Adapters.{Bubblewrap, LocalSandbox, ProcessAdapter}
  alias Cympho.RuntimePreflight

  setup do
    dir = new_test_dir!("lookup")

    [tools, server_bin, home, marks] =
      Enum.map(~w(tools server_bin home marks), &Path.join(dir, &1))

    Enum.each([tools, server_bin, home, marks], &File.mkdir!/1)

    set_test_env("HOME", home)
    set_test_env("PATH", "#{server_bin}:/usr/bin:/bin")
    set_test_env("CYMPHO_CLAUDE_COMMAND", nil)
    set_test_config(:claude_code_command, nil)
    set_test_config(:local_sandbox_tool_roots, [tools])

    bwrap = executable!(dir, "bwrap", ": > '#{Path.join(marks, "bwrap")}'; exit 1")
    set_test_config(:codex_bwrap_path, bwrap)

    for {name, real_tool} <- [
          {"bash", "/bin/bash"},
          {"sh", "/bin/sh"},
          {"which", "/usr/bin/which"}
        ] do
      executable!(server_bin, name, ": > '#{Path.join(marks, name)}'; exec '#{real_tool}' \"$@\"")
    end

    for name <- ~w(.cld .profile .bash_profile .bash_login .bashrc) do
      File.write!(Path.join(home, name), ": > '#{Path.join(marks, name)}'\n")
    end

    suffix = System.unique_integer([:positive])
    tool = "cympho-probe-tool-#{suffix}"
    server = "cympho-probe-server-#{suffix}"
    missing = "cympho-probe-missing-#{suffix}"
    tool_path = executable!(tools, tool, ": > '#{Path.join(marks, tool)}'")
    server_path = executable!(server_bin, server, ": > '#{Path.join(marks, server)}'")

    %{
      dir: dir,
      tools: tools,
      server_bin: server_bin,
      home: home,
      marks: marks,
      tool: tool,
      server: server,
      missing: missing,
      tool_path: tool_path,
      server_path: server_path
    }
  end

  test "agent Claude commands are looked up only in sandbox tool locations", ctx do
    with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
      assert RuntimePreflight.sandbox_command_found?("claude_code", ctx.tool, :agent)
      refute RuntimePreflight.sandbox_command_found?("claude_code", ctx.server, :agent)
      assert RuntimePreflight.sandbox_command_found?("claude_code", ctx.tool_path, :agent)
      refute RuntimePreflight.sandbox_command_found?("claude_code", ctx.server_path, :agent)

      escaped_path = "#{ctx.tools}/../server_bin/#{ctx.server}"
      refute RuntimePreflight.sandbox_command_found?("claude_code", escaped_path, :agent)

      refute RuntimePreflight.sandbox_command_found?("claude_code", ctx.tools, :agent)
      refute RuntimePreflight.sandbox_command_found?("claude_code", ctx.tool_path <> "/", :agent)
      refute RuntimePreflight.sandbox_command_found?("claude_code", "./#{ctx.tool}", :agent)
      refute RuntimePreflight.sandbox_command_found?("claude_code", 123, :agent)
      refute RuntimePreflight.sandbox_command_found?("claude_code", ctx.tool <> <<0>>, :agent)

      assert_passive(ctx, [
        ctx.tool,
        ctx.server,
        ctx.tool_path,
        ctx.server_path,
        escaped_path,
        ctx.tools,
        ctx.tool_path <> "/",
        "./#{ctx.tool}",
        123,
        ctx.tool <> <<0>>
      ])
    end
  end

  test "an agent's absolute command must be written without dot components", ctx do
    spellings = [
      "#{ctx.server_bin}/../tools/#{ctx.tool}",
      "#{ctx.dir}/absent/../tools/#{ctx.tool}",
      "#{ctx.tools}/./#{ctx.tool}",
      "#{ctx.tool_path}/."
    ]

    with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
      for spelling <- spellings do
        refute RuntimePreflight.sandbox_command_found?("claude_code", spelling, :agent)
      end

      assert_passive(ctx, spellings)
    end
  end

  test "server Claude commands can also use the server PATH and absolute files", ctx do
    with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
      assert RuntimePreflight.sandbox_command_found?("claude_code", ctx.server, :server)
      assert RuntimePreflight.sandbox_command_found?("claude_code", ctx.tool, :server)
      assert RuntimePreflight.sandbox_command_found?("claude_code", ctx.server_path, :server)
      refute RuntimePreflight.sandbox_command_found?("claude_code", ctx.missing, :server)
      assert_passive(ctx, [ctx.server, ctx.tool, ctx.server_path, ctx.missing])
    end
  end

  test "Process lookup agrees with the adapter without spawning which", ctx do
    with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
      for {command, found?} <- [
            {ctx.tool, true},
            {ctx.server, false},
            {ctx.server_path, true},
            {ctx.missing, false}
          ] do
        assert ProcessAdapter.available?(%{"command" => command}) == found?
        assert RuntimePreflight.sandbox_command_found?("process", command, :agent) == found?
      end

      refute RuntimePreflight.sandbox_command_found?("process", "./tool\0", :agent)
      assert_passive(ctx, [ctx.tool, ctx.server, ctx.server_path, ctx.missing, "./tool\0"])
    end
  end

  test "Claude preflight distinguishes configured commands from the server default", ctx do
    set_test_config(:claude_code_command, ctx.server)

    with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
      agent = %{adapter: :claude_code}

      assert %{status: :ok, detail: "#{ctx.server} was found on this machine."} ==
               command_result(agent, "Runtime command")

      for field <- [:config, :runtime_config] do
        configured = Map.put(agent, field, %{"command" => ctx.server})

        assert %{
                 status: :blocked,
                 detail: "#{ctx.server} was not found in /usr or a listed tool directory."
               } == command_result(configured, "Runtime command")
      end

      configured = Map.put(agent, :config, %{"command" => ctx.tool})

      assert %{status: :ok, detail: "#{ctx.tool} was found on this machine."} ==
               command_result(configured, "Runtime command")

      configured = Map.put(agent, :config, %{"command" => ctx.missing})

      assert %{
               status: :blocked,
               detail: "#{ctx.missing} was not found in /usr or a listed tool directory."
             } == command_result(configured, "Runtime command")

      assert_passive(ctx, [ctx.server, ctx.tool, ctx.missing])
    end
  end

  test "Process preflight defers a relative command to the checkout", ctx do
    with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
      agent = %{adapter: :process, config: %{"command" => "./tool"}}

      assert %{status: :ok, detail: "./tool is looked up in the checkout when a run starts."} ==
               command_result(agent, "Command")

      assert_passive(ctx, ["./tool"])
    end
  end

  test "Process preflight reports a missing sandbox prerequisite before the command", ctx do
    message = LocalSandbox.missing_prerequisite(true, nil)

    with_mock LocalSandbox, [:passthrough],
      required?: fn -> true end,
      missing_prerequisite: fn -> message end do
      agent = %{adapter: :process, config: %{"command" => ctx.tool}}
      assert %{status: :blocked, detail: message} == command_result(agent, "Command")
      assert_passive(ctx, [ctx.tool])
    end
  end

  describe "onboarding probes" do
    alias Cympho.Onboarding.Readiness
    alias Readiness.Shell

    setup do
      for key <-
            ~w(ANTHROPIC_API_KEY OPENAI_API_KEY CYMPHO_CODEX_SSH_AUTH_SOCK CYMPHO_CODEX_KNOWN_HOSTS) do
        set_test_env(key, nil)
      end

      for key <- [:anthropic_api_key, :openai_api_key], do: set_test_config(key, nil)
      set_test_env("CYMPHO_PROBE_SENTINEL", "synthetic-server-value")
      :ok
    end

    test "installed checks find tools by source without running anything", ctx do
      executable!(ctx.server_bin, "codex", ": > '#{Path.join(ctx.marks, "codex")}'")
      set_test_config(:claude_code_command, ctx.server)
      set_test_config(:readiness_prober, Shell)

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        assert Shell.installed?("claude_code", ctx.tool, :agent)
        refute Shell.installed?("claude_code", ctx.server, :agent)
        assert Shell.installed?("claude_code", ctx.server, :server)
        assert Shell.installed?("codex", "codex", :server)

        assert %{"installed" => false, "signed_in" => false} =
                 Readiness.check("claude_code", %{"command" => ctx.server})

        assert_passive(ctx, [ctx.tool, ctx.server, "codex"])
      end
    end

    @tag skip:
           if(:os.type() == {:unix, :linux},
             do: "the login-shell probe runs only off Linux",
             else: false
           )
    test "finds a program and reads a JSON answer", %{dir: dir} do
      ok =
        fake_program(dir, "ok-claude", ~s({"type":"result","is_error":false,"result":"ready"}), 0)

      refused = fake_program(dir, "refused-claude", ~s({"type":"result","is_error":true}), 0)
      failing = fake_program(dir, "failing-claude", "Invalid API key", 1)

      assert Readiness.Shell.installed?("claude_code", ok, :agent)
      refute Readiness.Shell.installed?("claude_code", Path.join(dir, "no-such-program"), :agent)

      assert Readiness.Shell.answers?("claude_code", ok, "claude-sonnet-5", :agent)
      refute Readiness.Shell.answers?("claude_code", refused, nil, :agent)
      refute Readiness.Shell.answers?("claude_code", failing, nil, :agent)
    end

    test "a command that starts with a dash is not read as an option of `command -v`" do
      refute Readiness.Shell.installed?("claude_code", "-p", :agent)
    end

    test "Claude answers with stdin and a read-only empty workspace", ctx do
      set_test_config(:anthropic_api_key, "synthetic-anthropic-app-key")
      set_test_env("ANTHROPIC_API_KEY", "synthetic-anthropic-os-key")
      install_probe_bwrap(ctx)
      command = probe_cli(ctx, ctx.tools, ctx.tool, ~S(printf '%s\n' '{"is_error":false}'))

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        assert Shell.answers?("claude_code", ctx.tool, "test-model", :agent)
        assert_probe_cleaned(ctx)
      end

      argv = probe_tokens(ctx, "argv")

      assert [_separator, ^command, "-p", "--bare", "--output-format", "json"] =
               Enum.drop_while(argv, &(&1 != "--"))

      assert File.read!(Path.join(ctx.marks, "stdin")) == "Reply with the single word: ready\n"
      workspace = File.read!(Path.join(ctx.marks, "cwd"))
      assert ["--ro-bind", workspace, workspace] in Enum.chunk_every(argv, 3, 1, :discard)
      assert ["--chdir", workspace] in Enum.chunk_every(argv, 2, 1, :discard)
      assert File.read!(Path.join(ctx.marks, "workspace-mode")) =~ ~r/^drwx------/
      assert File.read!(Path.join(ctx.marks, "workspace")) == ""
      assert File.read!(Path.join(ctx.marks, "fd4")) == "open"
      options = Enum.chunk_every(probe_tokens(ctx, "fd3"), 3)
      assert ["--setenv", "ANTHROPIC_MODEL", "test-model"] in options
      assert ["--setenv", "ANTHROPIC_API_KEY", "synthetic-anthropic-app-key"] in options
      assert File.read!(Path.join(ctx.marks, "port-env")) == ""
      assert File.read!(Path.join(ctx.marks, "key-presence")) == ""
      {:messages, messages} = Process.info(self(), :messages)

      refute Enum.any?(messages, fn
               {id, _} when is_port(id) or is_reference(id) -> true
               {:DOWN, _, _, _, _} -> true
               _ -> false
             end)
    end

    test "the blank form may use a server PATH command; explicitly typing it may not", ctx do
      install_probe_bwrap(ctx)
      command = probe_cli(ctx, ctx.server_bin, ctx.server, ~S(printf '%s\n' '{"is_error":false}'))
      set_test_config(:claude_code_command, ctx.server)
      set_test_config(:readiness_prober, Shell)
      before_dirs = probe_scratch_dirs()

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        refute Shell.answers?("claude_code", ctx.server, nil, :agent)
        assert_passive(ctx, [ctx.server])
        assert probe_scratch_dirs() == before_dirs
        refute Shell.answers?("claude_code", command, nil, :agent)
        assert_passive(ctx, [command])
        assert probe_scratch_dirs() == before_dirs
        assert Shell.answers?("claude_code", command, nil, :server)
        assert_probe_cleaned(ctx)
        assert %{"installed" => true, "signed_in" => true} = Readiness.check("claude_code", %{})
        assert_probe_cleaned(ctx)
      end

      assert ["--ro-bind", command, command] in Enum.chunk_every(
               probe_tokens(ctx, "argv"),
               3,
               1,
               :discard
             )
    end

    test "Claude rejects an error result or a nonzero exit", ctx do
      install_probe_bwrap(ctx)

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        for body <- [~S(printf '%s\n' '{"is_error":true}'), "printf 'Invalid API key'; exit 1"] do
          command = probe_cli(ctx, ctx.tools, ctx.tool, body)
          refute Shell.answers?("claude_code", command, nil, :agent)
          assert_probe_cleaned(ctx)
        end
      end
    end

    test "a sandbox setup failure logs one warning without the setup output", ctx do
      install_probe_bwrap(ctx, "printf 'bwrap: synthetic\\n'; exit 1")
      before_dirs = probe_scratch_dirs()

      log =
        ExUnit.CaptureLog.capture_log(
          [
            level: :warning,
            metadata: :all,
            colors: [enabled: false],
            format: "$level $metadata$message\n"
          ],
          fn ->
            with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
              refute Shell.answers?("claude_code", ctx.tool, nil, :agent)
              assert probe_scratch_dirs() == before_dirs
            end
          end
        )

      assert File.exists?(Path.join(ctx.marks, "bwrap"))

      assert [line] =
               log
               |> String.split("\n", trim: true)
               |> Enum.filter(&(&1 =~ "onboarding sign-in probe failed"))

      assert String.starts_with?(line, "warning ")
      assert line =~ "reason=sandbox_setup_failed "
      refute log =~ "synthetic"
    end

    test "Claude's deadline reaps a sleeping command before returning", ctx do
      install_probe_bwrap(ctx)
      command = probe_cli(ctx, ctx.tools, ctx.tool, "exec /bin/sleep 30")
      started = System.monotonic_time(:millisecond)

      refute Shell.claude_probe(command, nil, :agent, 3_000)
      assert System.monotonic_time(:millisecond) - started < 11_000
      assert_probe_cleaned(ctx)
    end

    test "output does not extend Claude's deadline", ctx do
      install_probe_bwrap(ctx)

      command =
        probe_cli(ctx, ctx.tools, ctx.tool, """
        for ((i=0; i<120; i++)); do
          printf 'progress\\n'
          : > '#{ctx.marks}/progress'
          /bin/sleep 0.05
        done
        printf '%s\\n' '{"is_error":false}'
        """)

      started = System.monotonic_time(:millisecond)

      log =
        ExUnit.CaptureLog.capture_log([metadata: [:reason]], fn ->
          refute Shell.claude_probe(command, nil, :agent, 3_000)
          assert System.monotonic_time(:millisecond) - started >= 3_000
          assert_probe_cleaned(ctx)
        end)

      assert File.exists?(Path.join(ctx.marks, "progress"))
      assert log =~ "reason=timeout"
    end

    test "Claude stops and reaps a command after more than 65536 bytes", ctx do
      install_probe_bwrap(ctx)

      command =
        probe_cli(ctx, ctx.tools, ctx.tool, """
        printf '%065537d' 0
        exec /bin/sleep 30
        """)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          refute Shell.claude_probe(command, nil, :agent, 5_000)
          assert_probe_cleaned(ctx)
        end)

      assert log =~ "output_limit_exceeded"
    end

    test "Claude's worker cleans up when the probe caller dies", ctx do
      install_probe_bwrap(ctx)
      command = probe_cli(ctx, ctx.tools, ctx.tool, "exec /bin/sleep 30")
      caller = spawn(fn -> Shell.claude_probe(command, nil, :agent, 20_000) end)
      on_exit(fn -> Process.exit(caller, :kill) end)

      assert probe_eventually(fn ->
               match?({:ok, <<_, _::binary>>}, File.read(Path.join(ctx.marks, "pid")))
             end)

      Process.exit(caller, :kill)
      assert_probe_cleaned(ctx, &probe_eventually/1)
    end

    test "only Linux readiness uses the contained Codex probe", ctx do
      alias Cympho.Adapters.CodexAdapter

      parent = self()

      executable!(ctx.server_bin, "codex", "exit 99")

      # Stand in for the legacy shell as well, so it cannot source host profiles.
      executable!(
        ctx.server_bin,
        "legacy-bash",
        ": > '#{Path.join(ctx.marks, "legacy")}'; exit 0"
      )

      File.rename!(Path.join(ctx.server_bin, "legacy-bash"), Path.join(ctx.server_bin, "bash"))

      with_mocks [
        {LocalSandbox, [:passthrough], required?: fn -> true end},
        {CodexAdapter, [:passthrough],
         probe: fn prompt, model, opts ->
           send(parent, {:probe, prompt, model, opts})
           :ok
         end}
      ] do
        assert Shell.answers?("codex", "codex", "test-model", :server)
        assert_received {:probe, "Reply with the single word: ready", "test-model", _opts}
        assert File.ls!(ctx.marks) == []

        :meck.expect(LocalSandbox, :required?, fn -> false end)
        assert Shell.answers?("codex", "codex", "test-model", :server)
        refute_received {:probe, _, _, _}
        assert File.ls!(ctx.marks) == ["legacy"]
      end
    end

    @tag skip: if(:os.type() == {:unix, :linux}, do: false, else: "requires Linux bubblewrap")
    test "real bubblewrap gives Claude a disposable home without host files or environment",
         ctx do
      set_test_config(:codex_bwrap_path, nil)
      marker = Path.join(ctx.home, "host-marker")
      File.write!(marker, "synthetic")
      parent = self()

      command =
        executable!(ctx.tools, ctx.tool, """
        if [ "$HOME" = /home/cympho ] && [ -z "${CYMPHO_PROBE_SENTINEL+x}" ] && [ ! -r '#{marker}' ]; then
          printf '%s\\n' '{"is_error":false}'
        else
          printf '%s\\n' '{"is_error":true}'
        fi
        """)

      with_mock LocalSandbox, [:passthrough],
        prepare: fn request ->
          send(parent, {:scratch, request.workspace})
          :meck.passthrough([request])
        end do
        assert Shell.answers?("claude_code", command, nil, :agent)
      end

      assert_received {:scratch, workspace}
      refute File.exists?(workspace)

      refute Enum.any?(Path.wildcard("/proc/[0-9]*/cwd"), fn path ->
               File.read_link(path) in [{:ok, workspace}, {:ok, workspace <> " (deleted)"}]
             end)
    end
  end

  defp install_probe_bwrap(ctx, body \\ nil) do
    capture = ~S"""
    marks=${0%/*}/marks
    : > "$marks/bwrap"
    printf '%s\0' "$@" > "$marks/argv"
    printf '%s' "${CYMPHO_PROBE_SENTINEL+x}" > "$marks/port-env"
    {
      for arg; do
        case "$arg" in
          *synthetic-anthropic-app-key*|*synthetic-anthropic-os-key*) printf 'argv\n'; break ;;
        esac
      done
      if /usr/bin/env | /usr/bin/grep -Fq -e synthetic-anthropic-app-key -e synthetic-anthropic-os-key; then
        printf 'env\n'
      fi
    } > "$marks/key-presence"
    /bin/cat <&3 > "$marks/fd3" || exit 96
    if ( : <&4 ) 2>/dev/null; then printf open > "$marks/fd4"; fi
    """

    body =
      body ||
        ~S"""
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --chdir) cd "$2" || exit 98; shift ;;
            --) shift; exec "$@" ;;
          esac
          shift
        done
        exit 99
        """

    set_test_config(:codex_bwrap_path, executable!(ctx.dir, "probe-bwrap", capture <> body))
  end

  defp probe_cli(ctx, directory, name, body) do
    executable!(directory, name, """
    /bin/ls -ld . > '#{ctx.marks}/workspace-mode'
    /bin/ls -A > '#{ctx.marks}/workspace'
    pwd -P > '#{ctx.marks}/cwd-line'
    IFS= read -r cwd < '#{ctx.marks}/cwd-line'
    printf '%s' "$cwd" > '#{ctx.marks}/cwd'
    /bin/cat > '#{ctx.marks}/stdin'
    printf '%s' "$$" > '#{ctx.marks}/pid'
    #{body}
    """)
  end

  defp probe_tokens(ctx, file) do
    ctx.marks
    |> Path.join(file)
    |> File.read!()
    |> :binary.split(<<0>>, [:global])
    |> Enum.drop(-1)
  end

  defp assert_probe_cleaned(ctx, poller \\ fn check -> check.() end) do
    pid = ctx.marks |> Path.join("pid") |> File.read!() |> String.to_integer()
    workspace = File.read!(Path.join(ctx.marks, "cwd"))

    assert ["--bind", home, "/home/cympho"] =
             probe_tokens(ctx, "argv")
             |> Enum.chunk_every(3, 1, :discard)
             |> Enum.find(&match?(["--bind", _, "/home/cympho"], &1))

    assert poller.(fn ->
             not File.exists?(Path.dirname(home)) and not File.exists?(workspace) and
               not probe_process_alive?(pid)
           end)
  end

  defp probe_process_alive?(pid) do
    # An exited child may still have a PID while its new parent reaps it.
    case System.cmd("/bin/ps", ["-o", "state=", "-p", Integer.to_string(pid)]) do
      {state, 0} -> not String.starts_with?(String.trim(state), ["Z", "X", "x"])
      {"", 1} -> false
    end
  end

  defp probe_scratch_dirs do
    [
      Path.wildcard(Path.join(System.tmp_dir!(), "cympho-probe-workspace-*")),
      case LocalSandbox.remembered_root() do
        nil -> []
        root -> Path.wildcard(Path.join(root, "runs/run-*"))
      end
    ]
  end

  defp probe_eventually(fun, attempts \\ 200) do
    fun.() or
      (attempts > 1 and
         (
           Process.sleep(25)
           probe_eventually(fun, attempts - 1)
         ))
  end

  defp command_result(agent, label) do
    RuntimePreflight.for_agent(agent, autonomy_enabled?: false).items
    |> Enum.find(&(&1.label == label))
    |> Map.take([:status, :detail])
  end

  defp assert_passive(ctx, commands) do
    assert File.ls!(ctx.marks) == []

    table = :cympho_shell_command_probe

    for command <- commands do
      assert :ets.whereis(table) == :undefined or :ets.lookup(table, command) == []
    end
  end

  defp new_test_dir!(label) do
    path =
      Path.join(System.tmp_dir!(), "cympho-probe-#{label}-#{System.unique_integer([:positive])}")

    File.mkdir!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    File.chmod!(path, 0o700)
    assert {:ok, real_path} = Bubblewrap.realpath(path)
    real_path
  end

  defp executable!(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/bash\n" <> body <> "\n")
    File.chmod!(path, 0o700)
    path
  end

  defp fake_program(dir, name, output, status) do
    executable!(dir, name, "printf '%s\\n' '#{output}'\nexit #{status}")
  end

  defp set_test_env(key, value) do
    previous = System.get_env(key)
    put_test_env(key, value)
    on_exit(fn -> put_test_env(key, previous) end)
  end

  defp put_test_env(key, nil), do: System.delete_env(key)
  defp put_test_env(key, value), do: System.put_env(key, value)

  defp set_test_config(key, value) do
    previous = Application.fetch_env(:cympho, key)
    put_test_config(key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:cympho, key, value)
        :error -> Application.delete_env(:cympho, key)
      end
    end)
  end

  defp put_test_config(key, nil), do: Application.delete_env(:cympho, key)
  defp put_test_config(key, value), do: Application.put_env(:cympho, key, value)
end
