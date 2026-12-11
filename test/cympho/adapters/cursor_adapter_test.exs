defmodule Cympho.Adapters.CursorAdapterTest do
  use ExUnit.Case, async: false

  import Mock

  alias Cympho.AdapterSessions
  alias Cympho.Adapters.{Bubblewrap, CursorAdapter, LocalSandbox}
  alias Cympho.RuntimeAdmission
  alias Cympho.Workspace

  @linux? :os.type() == {:unix, :linux}
  @probe_shell if(@linux?, do: "/usr/bin/sh", else: "/bin/sh")
  @probe_bash if(@linux?, do: "/usr/bin/bash", else: "/bin/bash")
  @receive_timeout 5_000
  @issue %{id: "cursor-terminal", title: "Cursor terminal ordering", description: "Run."}

  test "a Cursor output flood fails at the lower configured cap and reaps its child" do
    root = new_test_dir!("flood")
    pid_path = Path.join(root, "pid")
    go_path = Path.join(root, "go")
    agent_path = Path.join(root, "agent")

    sleep =
      if @linux?, do: "/usr/bin/sleep", else: System.find_executable("sleep") || "/bin/sleep"

    server =
      start_supervised!(
        {RuntimeAdmission, name: nil, max_total_runs: 1, max_local_runs: 1, memory_check?: false}
      )

    assert {:ok, token} = RuntimeAdmission.checkout(CursorAdapter, server)

    File.write!(
      agent_path,
      "#!#{@probe_shell}\necho $$ > #{pid_path}\nwhile [ ! -e #{go_path} ]; do #{sleep} 0.01; done\nwhile :; do printf 'tail-marker-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n'; done\n"
    )

    File.chmod!(agent_path, 0o755)

    session_id =
      CursorAdapter.run(@issue, "agent-1", self(),
        config: %{
          command: agent_path,
          workspace_path: root,
          timeout: 2_000,
          max_output_bytes: 16_384
        },
        max_output_bytes: 80_000_000,
        runtime_admission_claim: {token, server, :local_process}
      )

    assert_receive {:session_started, ^session_id}, 10_000
    assert eventually(fn -> File.exists?(pid_path) end, 400)
    if @linux?, do: assert(test_cli_alive?(root, pid_path))
    assert RuntimeAdmission.snapshot(server).total_running == 1
    assert {:error, :total_slots_exhausted} = RuntimeAdmission.available(CursorAdapter, server)
    File.write!(go_path, "go")

    assert_receive {:turn_ended_with_error, ^session_id, {:output_limit_exceeded, 16_384, tail}},
                   5_000

    assert byte_size(tail) <= 8_192
    assert tail =~ "tail-marker"
    refute_receive {:turn_completed, ^session_id, _}, 100
    refute test_cli_alive?(root, pid_path)
    assert eventually(fn -> not Cympho.AdapterSessions.registered?(session_id) end)
    assert eventually(fn -> RuntimeAdmission.snapshot(server).total_running == 0 end)
    assert :ok = RuntimeAdmission.available(CursorAdapter, server)
  end

  test "cancellation reports terminal only after the Cursor child exits" do
    root = new_test_dir!("terminal")

    marker = Path.join(root, "exited")
    pid_path = Path.join(root, "pid")
    agent_path = Path.join(root, "agent")

    File.write!(
      agent_path,
      """
      #!#{@probe_shell}
      on_exit() { printf exited > #{marker}; exit 0; }
      trap on_exit TERM HUP INT
      printf '%s' "$$" > #{pid_path}
      printf 'ready\\n'
      while true; do :; done
      """
    )

    File.chmod!(agent_path, 0o755)

    session_id =
      CursorAdapter.run(@issue, "agent-1", self(),
        config: %{command: agent_path, workspace_path: root, timeout: 30_000}
      )

    on_exit(fn ->
      assert :ok = Cympho.AdapterSessions.cancel_and_wait(session_id, :test_cleanup)
    end)

    assert Cympho.AdapterSessions.registered?(session_id)
    assert_receive {:session_started, ^session_id}, 3_000
    assert_receive {:turn_progress, ^session_id, _progress}, 2_000
    assert test_cli_alive?(root, pid_path)

    assert :ok = Cympho.AdapterSessions.cancel(session_id, :terminal_order_test)

    assert_receive {:turn_ended_with_error, ^session_id, {:cancelled, :terminal_order_test}},
                   2_000

    refute test_cli_alive?(root, pid_path)
  end

  test "pre-run setup exceptions emit one fixed terminal error and unregister" do
    session_id =
      CursorAdapter.run(
        %{"id" => fn -> :invalid_issue end},
        "agent-1",
        self(),
        config: %{"command" => "SENTINEL_MUST_NOT_LEAK"}
      )

    assert_receive {:turn_ended_with_error, ^session_id,
                    {:adapter_crash, :cursor_adapter_failed}},
                   1_000

    refute_receive {:session_started, ^session_id}, 100
    refute_receive {:turn_ended_with_error, ^session_id, _duplicate}, 100
    refute inspect(Process.info(self(), :messages)) =~ "SENTINEL_MUST_NOT_LEAK"
    refute Cympho.AdapterSessions.registered?(session_id)
  end

  test "run setup failures expose no exception or configured value" do
    sentinel = "CURSOR_SETUP_SECRET_SENTINEL"

    session_id =
      CursorAdapter.run(@issue, "agent-1", self(), config: %{"command" => {sentinel, self()}})

    assert_receive {:turn_ended_with_error, ^session_id, :cursor_process_failed}, 1_000
    refute_receive {:session_started, ^session_id}, 100
    refute_receive {:turn_ended_with_error, ^session_id, _duplicate}, 100
    refute inspect(Process.info(self(), :messages)) =~ sentinel
    refute Cympho.AdapterSessions.registered?(session_id)
  end

  test "does not inherit the BEAM environment while passing runtime env to Cursor" do
    root = new_test_dir!("env")

    env_path = Path.join(root, "env")
    agent_path = Path.join(root, "agent")
    set_test_env("CYMPHO_PARENT_ENV_TEST", "beam-secret-sentinel")

    File.write!(
      agent_path,
      """
      #!#{@probe_shell}
      printf '%s|%s|%s|%s' "$CYMPHO_PARENT_ENV_TEST" "$CURSOR_RUNTIME_ENV_TEST" "$TERM" "${PATH:+path}" > #{env_path}
      printf '{"result":"ok"}\\n'
      """
    )

    File.chmod!(agent_path, 0o755)

    session_id =
      CursorAdapter.run(@issue, "agent-1", self(),
        config: %{
          command: agent_path,
          workspace_path: root,
          timeout: 5_000,
          env: %{"CURSOR_RUNTIME_ENV_TEST" => "from-runtime"}
        }
      )

    assert_receive {:turn_completed, ^session_id, _output}, 5_000
    assert File.read!(env_path) == "|from-runtime|dumb|path"
  end

  test "keeps the host CURSOR_API_KEY and lets the runtime env override it" do
    root = new_test_dir!("key")

    env_path = Path.join(root, "env")
    agent_path = Path.join(root, "agent")
    set_test_env("CURSOR_API_KEY", "host-cursor-key")

    File.write!(agent_path, """
    #!#{@probe_shell}
    printf '%s' "$CURSOR_API_KEY" > #{env_path}
    printf '{"result":"ok"}\\n'
    """)

    File.chmod!(agent_path, 0o755)

    session_id =
      CursorAdapter.run(@issue, "agent-1", self(),
        config: %{command: agent_path, workspace_path: root, timeout: 5_000}
      )

    assert_receive {:turn_completed, ^session_id, _output}, 5_000
    assert File.read!(env_path) == "host-cursor-key"

    session_id =
      CursorAdapter.run(@issue, "agent-1", self(),
        config: %{
          command: agent_path,
          workspace_path: root,
          timeout: 5_000,
          env: %{"CURSOR_API_KEY" => "runtime-cursor-key"}
        }
      )

    assert_receive {:turn_completed, ^session_id, _output}, 5_000
    assert File.read!(env_path) == "runtime-cursor-key"
  end

  test "redacts the host CURSOR_API_KEY when the CLI echoes it" do
    root = new_test_dir!("host-key")

    agent_path = Path.join(root, "agent")
    set_test_env("CURSOR_API_KEY", "host-cursor-sentinel-0123")

    File.write!(agent_path, """
    #!#{@probe_shell}
    printf '%s\\n' "rate limit exceeded for key $CURSOR_API_KEY"
    """)

    File.chmod!(agent_path, 0o755)

    session_id =
      CursorAdapter.run(@issue, "agent-1", self(),
        config: %{command: agent_path, workspace_path: root, timeout: 5_000}
      )

    assert_receive {:turn_ended_with_error, ^session_id,
                    {:provider_failure, :rate_limited, snippet}},
                   5_000

    assert snippet =~ "for key [REDACTED]"
    refute snippet =~ "host-cursor-sentinel"
  end

  test "redacts a run secret that spans the provider failure snippet cut" do
    issue = %{@issue | id: Ecto.UUID.generate()}
    root = managed_checkout!(issue.id)

    agent_path = Path.join(root, "agent")
    secret = "plain-deploy-sentinel-" <> String.duplicate("Q", 20)
    output = "rate limit exceeded " <> String.duplicate("x", 470) <> " " <> secret <> " done"
    File.write!(agent_path, "#!#{@probe_shell}\nprintf '%s' '#{output}'\n")
    File.chmod!(agent_path, 0o755)

    context = %Cympho.RuntimeContext{
      issue_id: issue.id,
      agent_id: "agent-1",
      adapter: :cursor,
      adapter_config: %{},
      cwd: root,
      env: %{"DEPLOY_VALUE" => secret},
      secret_keys: ["DEPLOY_VALUE"]
    }

    session_id =
      CursorAdapter.run(issue, "agent-1", self(),
        config: %{command: agent_path, workspace_path: root, timeout: 5_000},
        cwd: root,
        runtime_context: context
      )

    assert_receive {:turn_ended_with_error, ^session_id,
                    {:provider_failure, :rate_limited, snippet}},
                   5_000

    refute snippet =~ "plain-dep"
    assert snippet =~ "[REDACTE"
  end

  test "redacts a run secret holding a quote or backslash from the CLI's JSON error" do
    issue = %{@issue | id: Ecto.UUID.generate()}
    root = managed_checkout!(issue.id)

    agent_path = Path.join(root, "agent")
    error_path = Path.join(root, "error.json")
    secret = ~s(pa"ss\\word-sentinel-0123)
    error = %{"type" => "error", "message" => "rate limit exceeded for key #{secret}"}
    File.write!(error_path, Jason.encode!(error) <> "\n")
    File.write!(agent_path, "#!#{@probe_shell}\ncat '#{error_path}'\n")
    File.chmod!(agent_path, 0o755)

    context = %Cympho.RuntimeContext{
      issue_id: issue.id,
      agent_id: "agent-1",
      adapter: :cursor,
      adapter_config: %{},
      cwd: root,
      env: %{"DEPLOY_VALUE" => secret},
      secret_keys: ["DEPLOY_VALUE"]
    }

    session_id =
      CursorAdapter.run(issue, "agent-1", self(),
        config: %{command: agent_path, workspace_path: root, timeout: 5_000},
        cwd: root,
        runtime_context: context
      )

    assert_receive {:turn_ended_with_error, ^session_id,
                    {:provider_failure, :rate_limited, snippet}},
                   5_000

    assert snippet =~ "for key [REDACTED]"
    refute snippet =~ "word-sentinel"
  end

  test "protected prompt input budget overflow prevents cursor invocation and does not rescue into fallback prompt" do
    root =
      Path.join(System.tmp_dir!(), "cympho-cursor-overflow-#{System.unique_integer([:positive])}")

    marker = Path.join(root, "executed")
    agent_path = Path.join(root, "agent")
    File.mkdir_p!(root)

    File.write!(
      agent_path,
      """
      #!/bin/sh
      printf executed > #{marker}
      exit 0
      """
    )

    File.chmod!(agent_path, 0o755)

    on_exit(fn -> File.rm_rf!(root) end)

    session_id =
      CursorAdapter.run(@issue, "agent-1", self(),
        config: %{
          command: agent_path,
          timeout: 5_000,
          input_budget_bytes: 100
        }
      )

    assert_receive {:turn_ended_with_error, ^session_id,
                    {:prompt_input_budget_exceeded, details}},
                   5_000

    assert details.budget_bytes == 100
    refute File.exists?(marker)
    refute_receive {:session_started, ^session_id}, 100
    refute_receive {:turn_completed, ^session_id, _}, 100
  end

  test "only prepares the managed checkout for a sandboxed run with a runtime context" do
    issue = %{@issue | id: Ecto.UUID.generate()}
    cwd = managed_checkout!(issue.id)
    other_id = Ecto.UUID.generate()
    other_cwd = managed_checkout!(other_id)
    child = Path.join(cwd, "child")
    File.mkdir!(child)
    root = Workspace.workspace_root()

    context = %Cympho.RuntimeContext{
      issue_id: issue.id,
      agent_id: "agent-1",
      adapter: :cursor,
      adapter_config: %{},
      cwd: cwd
    }

    run = fn selected_config, supplied ->
      CursorAdapter.run(issue, "agent-1", self(),
        cwd: cwd,
        config: Map.put(selected_config, "command", "/usr/bin/true"),
        runtime_context: supplied
      )
    end

    owner = self()

    with_mock LocalSandbox, [:passthrough],
      required?: fn -> true end,
      prepare: fn request ->
        send(owner, {:sandbox_request, request.workspace})
        {:error, :local_isolation_unavailable}
      end do
      session = run.(%{"workspace_path" => cwd}, context)
      assert_receive {:sandbox_request, ^cwd}, @receive_timeout
      assert_sandbox_refusal(session, :local_isolation_unavailable)

      for {selected_config, supplied} <- [
            {%{"workspace_path" => other_cwd}, %{context | issue_id: other_id, cwd: other_cwd}},
            {%{"workspace_path" => child}, %{context | cwd: child}},
            {%{"workspace_path" => root}, %{context | cwd: root}},
            {%{"workspace_path" => other_cwd}, %{context | cwd: other_cwd}},
            {%{"workspace_path" => cwd}, %{cwd: cwd}},
            {%{"workspace_path" => child}, context},
            {%{"cwd" => child}, context}
          ] do
        session = run.(selected_config, supplied)
        assert_sandbox_refusal(session, :local_workspace_unavailable)
        refute_received {:sandbox_request, _}
      end
    end
  end

  describe "sandboxed run/4" do
    setup do
      dir = new_test_dir!("sandbox")
      cwd = Path.join(dir, "checkout")
      File.mkdir!(cwd)
      set_test_env("CURSOR_API_KEY", "synthetic-default-key")
      set_test_env("HOME", dir)
      set_test_config(:local_sandbox_tool_roots, [])

      fake =
        executable!(
          dir,
          "fake-bwrap",
          ~S"""
          directory=${0%/*}
          printf '%s\0' "$@" > "$directory/argv"
          printf '%s|%s' "${CURSOR_API_KEY+x}" "${CURSOR_RUN_VALUE+x}" > "$directory/port-env"
          cat <&3 > "$directory/fd3" || exit 96
          if ( : <&4 ) 2>/dev/null; then printf open > "$directory/fd4"; fi
          while IFS= read -r -d '' flag && IFS= read -r -d '' name && IFS= read -r -d '' value; do
            [ "$flag" = --setenv ] || exit 97
            export "$name=$value"
          done < "$directory/fd3"
          while [ "$#" -gt 0 ]; do
            case "$1" in
              --chdir) cd "$2" || exit 98; shift ;;
              --) shift; exec "$@" ;;
            esac
            shift
          done
          exit 99
          """,
          @probe_bash
        )

      set_test_config(:codex_bwrap_path, fake)
      %{dir: dir, cwd: cwd, fake: fake}
    end

    for basename <- ~w(agent cursor-agent) do
      test "keeps the #{basename} prompt in one argument and passes environment only through fd3",
           ctx do
        command =
          executable!(
            ctx.cwd,
            unquote(basename),
            ~S"""
            if LC_ALL=C IFS= read -r -t 1 -d '' -n 1 byte; then printf x > stdin; fi
            printf '%s|%s|%s|%s' "$CURSOR_API_KEY" "$CURSOR_RUN_VALUE" "$TERM" "${EMPTY_RUN+x}" > env
            printf '{"result":"ok"}\n'
            """,
            @probe_bash
          )

        prompt = "first 'line'\nsecond \"line\" with $cash"
        run_value = "synthetic run value 'quoted'"
        set_test_env("CURSOR_API_KEY", "synthetic-host-key")
        set_test_env("CURSOR_RUN_VALUE", "synthetic-inherited-value")

        config = %{
          command: command,
          workspace_path: ctx.cwd,
          cwd: ctx.dir,
          model: "synthetic-model",
          mode: "plan",
          force: true,
          env: %{"CURSOR_RUN_VALUE" => run_value, "EMPTY_RUN" => ""}
        }

        with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
          for {config, key} <- [
                {config, "synthetic-host-key"},
                {put_in(config.env["CURSOR_API_KEY"], "synthetic-run-key"), "synthetic-run-key"}
              ] do
            session =
              CursorAdapter.run(@issue, "agent-1", self(),
                config: config,
                budgeted_prompt: prompt
              )

            assert_receive {:session_started, ^session}, @receive_timeout
            assert_receive {:turn_completed, ^session, %{"result" => "ok"}}, @receive_timeout

            args = recorded_tokens(ctx, "argv")

            assert Enum.drop_while(args, &(&1 != "--")) ==
                     [
                       "--",
                       command,
                       "-p",
                       prompt,
                       "--output-format",
                       "json",
                       "--mode",
                       "plan",
                       "--force",
                       "--model",
                       "synthetic-model"
                     ]

            assert ["--bind", ctx.cwd, ctx.cwd] in triples(args)
            refute ["--ro-bind", ctx.cwd, ctx.cwd] in triples(args)
            refute ["--args", "4"] in Enum.chunk_every(args, 2, 1, :discard)
            refute File.exists?(Path.join(ctx.dir, "fd4"))
            refute File.exists?(Path.join(ctx.cwd, "stdin"))
            assert File.read!(Path.join(ctx.dir, "port-env")) == "|"

            run = ctx |> recorded_tokens("fd3") |> triples()
            assert ["--setenv", "CURSOR_API_KEY", key] in run
            assert ["--setenv", "CURSOR_RUN_VALUE", run_value] in run
            assert ["--setenv", "TERM", "dumb"] in run
            refute Enum.any?(run, &match?(["--setenv", "EMPTY_RUN", _], &1))
            refute Enum.any?(args, &String.contains?(&1, [key, "synthetic-host-key", run_value]))
            assert File.read!(Path.join(ctx.cwd, "env")) == "#{key}|#{run_value}|dumb|"
            refute File.exists?(sandbox_run_dir(ctx))
            assert_sandbox_stopped(session)
          end
        end
      end
    end

    test "keeps the legacy prompt on stdin even if cursor resolves to an agent basename", ctx do
      command =
        executable!(
          ctx.cwd,
          "agent",
          ~S"""
          IFS= read -r first && IFS= read -r second || exit 96
          printf '%s\n' "$first" "$second" > stdin
          if LC_ALL=C IFS= read -r -t 1 -d '' -n 1 extra; then
            if [ -n "$extra" ]; then printf '%s' "$extra"; else printf '\0'; fi > stdin-extra
          fi
          printf '{"result":"ok"}\n'
          """,
          @probe_bash
        )

      cursor = Path.join(ctx.cwd, "cursor")
      File.ln_s!(command, cursor)
      prompt = "  first 'line'\\\nsecond \"line\" with $cash  "

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        session =
          CursorAdapter.run(@issue, "agent-1", self(),
            config: %{
              "command" => cursor,
              "cwd" => ctx.cwd,
              "headless" => true,
              "model" => "test"
            },
            budgeted_prompt: prompt
          )

        assert_receive {:turn_completed, ^session, %{"result" => "ok"}}, @receive_timeout
        args = recorded_tokens(ctx, "argv")

        assert Enum.drop_while(args, &(&1 != "--")) ==
                 [
                   "--",
                   command,
                   "--cli",
                   "--format",
                   "json",
                   "--quiet",
                   "--headless",
                   "--model",
                   "test"
                 ]

        assert File.read!(Path.join(ctx.cwd, "stdin")) == prompt <> "\n"
        refute File.exists?(Path.join(ctx.cwd, "stdin-extra"))
        assert ["--bind", ctx.cwd, ctx.cwd] in triples(args)
        assert_sandbox_stopped(session)
      end
    end

    test "mounts standard workspaces writable and planning and ask workspaces read-only", ctx do
      command = executable!(ctx.cwd, "agent", ~S(printf '{"result":"ok"}\n'))
      argv_path = Path.join(ctx.dir, "argv")

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        for {work_mode, flag} <- [
              {%{work_mode: :standard}, "--bind"},
              {%{work_mode: :planning}, "--ro-bind"},
              {%{work_mode: :ask}, "--ro-bind"},
              {%{work_mode: "ask"}, "--ro-bind"},
              {%{"work_mode" => "planning"}, "--ro-bind"},
              {%{"work_mode" => :ask}, "--ro-bind"}
            ] do
          assert File.rm(argv_path) in [:ok, {:error, :enoent}]
          session = sandbox_run(command, ctx.cwd, issue: Map.merge(@issue, work_mode))
          assert_receive {:turn_completed, ^session, %{"result" => "ok"}}, @receive_timeout
          args = recorded_tokens(ctx, "argv")
          opposite = if flag == "--bind", do: "--ro-bind", else: "--bind"
          assert [flag, ctx.cwd, ctx.cwd] in triples(args)
          refute [opposite, ctx.cwd, ctx.cwd] in triples(args)
          refute "--mode" in args
          assert_sandbox_stopped(session)
        end
      end
    end

    test "refuses runs without bubblewrap without starting", ctx do
      command = executable!(ctx.cwd, "agent", "touch ran")
      set_test_config(:codex_bwrap_path, Path.join(ctx.dir, "missing-bwrap"))
      before = sandbox_run_dirs()

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        with_mock Bubblewrap, [:passthrough], binary: fn -> nil end do
          assert_sandbox_refusal(sandbox_run(command, ctx.cwd), :local_isolation_unavailable)
        end
      end

      assert sandbox_run_dirs() == before
      refute File.exists?(Path.join(ctx.cwd, "ran"))
      refute File.exists?(Path.join(ctx.dir, "argv"))
    end

    test "refuses missing and linked workspaces, and commands outside mounted roots", ctx do
      marker = Path.join(ctx.dir, "ran")
      inside = executable!(ctx.cwd, "agent", "touch '#{marker}'")
      outside = executable!(ctx.dir, "agent", "touch '#{marker}'")
      link = Path.join(ctx.dir, "linked-checkout")
      File.ln_s!(ctx.cwd, link)
      before = sandbox_run_dirs()

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        with_mock Bubblewrap, [:passthrough], binary: fn -> nil end do
          assert_sandbox_refusal(sandbox_run(inside, nil), :local_workspace_unavailable)
        end

        assert_sandbox_refusal(sandbox_run(inside, link), :local_workspace_unavailable)
        assert_sandbox_refusal(sandbox_run(outside, ctx.cwd), :local_command_unavailable)
      end

      assert sandbox_run_dirs() == before
      refute File.exists?(marker)
      refute File.exists?(Path.join(ctx.dir, "argv"))
    end

    test "classifies setup output only at non-zero sandbox exit, including a split prefix", ctx do
      command = executable!(ctx.cwd, "agent", "exit 97")
      gate = Path.join(ctx.dir, "gate")
      before = sandbox_run_dirs()

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        for {body, expected, split?} <- [
              {"printf 'bwrap: synthetic failure\\n'; exit 1", :local_isolation_unavailable,
               false},
              {"printf bwra; while [ ! -f '#{gate}' ]; do sleep 0.01; done\n" <>
                 "printf 'p: synthetic failure\\n'; exit 1", :local_isolation_unavailable, true},
              {"printf 'bwrap: rate limit exceeded\\n'; exit 1", :local_isolation_unavailable,
               false},
              {"printf 'bwrap: synthetic failure\\n'; exit 0",
               {:parse_error, "bwrap: synthetic failure"}, false},
              {"printf 'ordinary failure\\n'; exit 2", {:exit_code, 2}, false}
            ] do
          File.write!(ctx.fake, "#!#{@probe_shell}\n" <> body <> "\n")
          session = sandbox_run(command, ctx.cwd)
          assert_receive {:session_started, ^session}, @receive_timeout

          if split? do
            assert_receive {:turn_progress, ^session, %{bytes: 4}}, @receive_timeout
            File.touch!(gate)
          end

          assert_receive {:turn_ended_with_error, ^session, ^expected}, @receive_timeout
          assert sandbox_run_dirs() == before
          assert_sandbox_stopped(session)
        end
      end
    end

    test "an unsandboxed nonzero exit with setup-looking output remains an exit code", ctx do
      command = executable!(ctx.cwd, "agent", "printf 'bwrap: synthetic failure\\n'; exit 1")

      with_mock LocalSandbox, [:passthrough], required?: fn -> false end do
        session = sandbox_run(command, ctx.cwd)
        assert_receive {:turn_ended_with_error, ^session, {:exit_code, 1}}, @receive_timeout
        assert_sandbox_stopped(session)
        refute File.exists?(Path.join(ctx.dir, "argv"))
      end
    end

    test "output cap suppresses setup text but keeps ordinary output tails", ctx do
      command = executable!(ctx.cwd, "agent", "exit 97")
      before = sandbox_run_dirs()

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        for {prefix, expected} <- [{"bwrap: ", ""}, {"ordinary ", "ordinary line\n"}] do
          File.write!(
            ctx.fake,
            "#!#{@probe_shell}\nwhile :; do printf '#{prefix}line\\n'; done\n"
          )

          session = sandbox_run(command, ctx.cwd, max_output_bytes: 256)

          assert_receive {:turn_ended_with_error, ^session, {:output_limit_exceeded, 256, tail}},
                         @receive_timeout

          if expected == "" do
            assert tail == ""
          else
            assert String.starts_with?(tail, expected)
          end

          assert sandbox_run_dirs() == before
          assert_sandbox_stopped(session)
        end
      end
    end

    test "an unsandboxed output cap keeps complete setup-looking lines in the tail", ctx do
      line = "bwrap: line\n"
      command = executable!(ctx.cwd, "agent", "printf '%s' '#{String.duplicate(line, 22)}'")

      with_mock LocalSandbox, [:passthrough], required?: fn -> false end do
        session = sandbox_run(command, ctx.cwd, max_output_bytes: 256)

        assert_receive {:turn_ended_with_error, ^session, {:output_limit_exceeded, 256, tail}},
                       @receive_timeout

        assert tail == String.duplicate(line, 21)
        assert_sandbox_stopped(session)
        refute File.exists?(Path.join(ctx.dir, "argv"))
      end
    end

    test "removes the disposable home before reporting CLI failure or cancellation", ctx do
      command = executable!(ctx.cwd, "agent", "exit 2")

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        session = sandbox_run(command, ctx.cwd)
        assert_receive {:turn_ended_with_error, ^session, {:exit_code, 2}}, @receive_timeout
        refute File.exists?(sandbox_run_dir(ctx))
        assert_sandbox_stopped(session)

        executable!(ctx.cwd, "agent", "printf 'ready\\n'; while :; do :; done")
        session = sandbox_run(command, ctx.cwd)
        assert_receive {:turn_progress, ^session, _}, @receive_timeout
        run_dir = sandbox_run_dir(ctx)
        assert File.dir?(Path.join(run_dir, "home"))
        assert :ok = AdapterSessions.cancel(session, :test_cancel)

        assert_receive {:turn_ended_with_error, ^session, {:cancelled, :test_cancel}},
                       @receive_timeout

        refute File.exists?(run_dir)
        assert_sandbox_stopped(session)
      end
    end

    test "removes the run directory when opening the sandbox port fails", ctx do
      command = executable!(ctx.cwd, "agent", "exit 97")
      before = sandbox_run_dirs()

      with_mock LocalSandbox, [:passthrough],
        required?: fn -> true end,
        prepare: fn request ->
          {:ok, launch} = :meck.passthrough([request])
          {:ok, %{launch | executable: Path.join(ctx.dir, "missing-launcher")}}
        end do
        session = sandbox_run(command, ctx.cwd)

        assert_receive {:turn_ended_with_error, ^session, :cursor_process_failed},
                       @receive_timeout

        assert sandbox_run_dirs() == before
        assert_sandbox_stopped(session)
        refute_received {:session_started, ^session}
      end
    end
  end

  defp sandbox_run(command, cwd, opts \\ []) do
    {issue, opts} = Keyword.pop(opts, :issue, @issue)
    config = %{command: command, timeout: @receive_timeout}
    config = if cwd, do: Map.put(config, :workspace_path, cwd), else: config

    CursorAdapter.run(
      issue,
      "agent-1",
      self(),
      [config: config, budgeted_prompt: "probe"] ++ opts
    )
  end

  defp assert_sandbox_refusal(session, reason) do
    assert_receive {:turn_ended_with_error, ^session, ^reason}, @receive_timeout
    assert_sandbox_stopped(session)
    refute_received {:session_started, ^session}
  end

  defp assert_sandbox_stopped(session) do
    assert :ok = AdapterSessions.wait_for_exit(session)
    refute AdapterSessions.registered?(session)
  end

  defp recorded_tokens(ctx, file) do
    ctx.dir |> Path.join(file) |> File.read!() |> :binary.split(<<0>>, [:global]) |> Enum.drop(-1)
  end

  defp triples(tokens), do: Enum.chunk_every(tokens, 3, 1, :discard)

  defp sandbox_run_dir(ctx) do
    ["--bind", home, "/home/cympho"] =
      ctx
      |> recorded_tokens("argv")
      |> triples()
      |> Enum.find(&match?(["--bind", _, "/home/cympho"], &1))

    run_dir = Path.dirname(home)
    assert home == Path.join(run_dir, "home")
    assert Path.dirname(run_dir) == Path.join(LocalSandbox.remembered_root(), "runs")
    assert String.starts_with?(Path.basename(run_dir), "run-")
    run_dir
  end

  defp sandbox_run_dirs do
    case LocalSandbox.remembered_root() do
      nil -> []
      root -> Path.wildcard(Path.join(root, "runs/run-*"))
    end
  end

  defp managed_checkout!(issue_id) do
    cwd = Workspace.workspace_path(issue_id)
    File.mkdir_p!(cwd)
    on_exit(fn -> File.rm_rf!(cwd) end)
    cwd
  end

  defp new_test_dir!(name) do
    path =
      Path.join(System.tmp_dir!(), "cympho-cursor-#{name}-#{System.unique_integer([:positive])}")

    File.mkdir!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    assert {:ok, real_path} = Bubblewrap.realpath(path)
    real_path
  end

  defp executable!(dir, name, body, shell \\ @probe_shell) do
    path = Path.join(dir, name)
    File.write!(path, "#!#{shell}\n" <> body <> "\n")
    File.chmod!(path, 0o700)
    path
  end

  defp set_test_env(key, value) do
    previous = System.get_env(key)
    System.put_env(key, value)

    on_exit(fn ->
      if previous, do: System.put_env(key, previous), else: System.delete_env(key)
    end)
  end

  defp set_test_config(key, value) do
    previous = Application.fetch_env(:cympho, key)
    Application.put_env(:cympho, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:cympho, key, value)
        :error -> Application.delete_env(:cympho, key)
      end
    end)
  end

  defp test_cli_alive?(cwd, pid_path) do
    if @linux? do
      # The CLI's PID file uses the sandbox's private PID namespace.
      Enum.any?(Path.wildcard("/proc/[0-9]*/cwd", match_dot: false), fn path ->
        File.read_link(path) == {:ok, cwd}
      end)
    else
      child_pid = pid_path |> File.read!() |> String.trim()
      {_output, code} = System.cmd("/bin/kill", ["-0", child_pid], stderr_to_stdout: true)
      code == 0
    end
  end

  defp eventually(fun, attempts \\ 200) do
    cond do
      fun.() -> true
      attempts <= 1 -> false
      true -> Process.sleep(25) && eventually(fun, attempts - 1)
    end
  end
end
