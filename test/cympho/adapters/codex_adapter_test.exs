defmodule Cympho.Adapters.CodexAdapterTest do
  use ExUnit.Case, async: false

  import Mock

  alias Cympho.AdapterSessions
  alias Cympho.Adapters.{Bubblewrap, CodexAdapter, Error, LocalSandbox, ProviderProxy}
  alias Cympho.RuntimeContext
  alias Cympho.RuntimeAdmission
  alias Cympho.Workspace

  @issue %{id: "issue-1", title: "Test issue", description: "Exercise the adapter."}

  test "a Codex output flood fails without completing truncated JSON" do
    pid_path =
      Path.join(System.tmp_dir!(), "cympho-codex-flood-#{System.unique_integer([:positive])}")

    go_path = pid_path <> ".go"
    sleep = System.find_executable("sleep") || "/bin/sleep"

    on_exit(fn ->
      File.rm(pid_path)
      File.rm(go_path)
    end)

    server =
      start_supervised!(
        {RuntimeAdmission, name: nil, max_total_runs: 1, max_local_runs: 1, memory_check?: false}
      )

    assert {:ok, token} = RuntimeAdmission.checkout(CodexAdapter, server)

    with_fake_codex(
      "echo $$ > #{pid_path}\nwhile [ ! -e #{go_path} ]; do #{sleep} 0.01; done\nwhile :; do printf 'tail-marker-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n'; done",
      fn ->
        session_id =
          CodexAdapter.run(@issue, "agent-1", self(),
            config: %{"timeout" => 2_000, "max_output_bytes" => 16_384},
            cwd: System.tmp_dir!(),
            runtime_admission_claim: {token, server, :local_process}
          )

        assert_receive {:session_started, ^session_id}, 10_000
        assert eventually(fn -> File.exists?(pid_path) end, 400)
        assert RuntimeAdmission.snapshot(server).total_running == 1
        assert {:error, :total_slots_exhausted} = RuntimeAdmission.available(CodexAdapter, server)
        File.write!(go_path, "go")

        assert_receive {:turn_ended_with_error, ^session_id,
                        {:output_limit_exceeded, 16_384, tail}},
                       5_000

        assert byte_size(tail) <= 8_192
        assert tail =~ "tail-marker"
        refute_receive {:turn_completed, ^session_id, _}, 100
        child_pid = pid_path |> File.read!() |> String.trim()

        assert {_output, code} =
                 System.cmd("/bin/kill", ["-0", child_pid], stderr_to_stdout: true)

        assert code != 0
        assert eventually(fn -> not Cympho.AdapterSessions.registered?(session_id) end)
        assert eventually(fn -> RuntimeAdmission.snapshot(server).total_running == 0 end)
        assert :ok = RuntimeAdmission.available(CodexAdapter, server)
      end
    )
  end

  test "reports missing codex command" do
    with_empty_path(fn ->
      session_id = CodexAdapter.run(@issue, "agent-1", self(), config: %{"timeout" => 100})

      assert_receive {:turn_ended_with_error, ^session_id, reason}, 3_000
      assert reason =~ "codex binary not found in PATH"
      refute_receive {:session_started, ^session_id}, 100
    end)
  end

  test "reports non-zero command exits" do
    with_fake_codex(
      """
      echo provider failed
      exit 7
      """,
      fn ->
        session_id =
          CodexAdapter.run(@issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: System.tmp_dir!()
          )

        assert_receive {:session_started, ^session_id}, 3_000
        assert_receive {:turn_ended_with_error, ^session_id, reason}, 6_000
        assert reason =~ "Codex exited with status 7"
        assert reason =~ "provider failed"
      end
    )
  end

  test "a refused or missing bubblewrap ends the turn with the fixed refusal and no output" do
    with_fake_codex(
      """
      printf ran > ./ran
      printf '%s\\n' '{"type":"item.completed","item":{"type":"agent_message","text":"ran"}}'
      """,
      false,
      fn dir ->
        File.write!(
          Path.join(dir, "bwrap"),
          """
          #!/bin/sh
          printf 'bwrap: synthetic refusal\\n' >&2
          printf '%s\\n' '{"type":"turn.completed","usage":{"input_tokens":120,"output_tokens":7}}' >&2
          exit 1
          """
        )

        denied_session_id =
          CodexAdapter.run(@issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: dir
          )

        assert_session_transcript(
          denied_session_id,
          true,
          {:turn_ended_with_error, denied_session_id, :local_isolation_unavailable}
        )

        attrs =
          Error.run_attrs(:local_isolation_unavailable, %{},
            adapter: "codex",
            detail: "synthetic setup detail"
          )

        assert attrs.log_excerpt == nil
        assert attrs.run_metadata["adapter_error"]["category"] == "runtime_blocked"

        assert attrs.run_metadata["adapter_error"]["message"] ==
                 "Local agent isolation is unavailable."

        refute Map.has_key?(attrs.run_metadata["adapter_error"], "detail")
        refute Map.has_key?(attrs.run_metadata["adapter_error"], "raw")

        with_mock Bubblewrap, [:passthrough], binary: fn -> nil end do
          missing_session_id =
            CodexAdapter.run(@issue, "agent-1", self(),
              config: %{"timeout" => 5_000},
              cwd: dir
            )

          assert_session_transcript(
            missing_session_id,
            false,
            {:turn_ended_with_error, missing_session_id, :local_isolation_unavailable}
          )
        end

        refute File.exists?(Path.join(dir, "ran"))
      end
    )
  end

  test "an output limit crossed during a bubblewrap setup failure reports an empty tail" do
    with_fake_codex(
      """
      printf ran > ./ran
      """,
      false,
      fn dir ->
        File.write!(
          Path.join(dir, "bwrap"),
          """
          #!/bin/sh
          printf 'bwrap: synthetic refusal\\n' >&2
          printf '%s\\n' '{"type":"turn.completed","usage":{"input_tokens":120,"output_tokens":7}}' >&2
          printf 'synthetic setup sentinel\\n' >&2
          i=0
          while [ "$i" -lt 20 ]; do printf 'synthetic setup padding line xxxxxxxxxx\\n' >&2; i=$((i + 1)); done
          exit 1
          """
        )

        session_id =
          CodexAdapter.run(@issue, "agent-1", self(),
            config: %{"timeout" => 5_000, "max_output_bytes" => 128},
            cwd: dir
          )

        # The usage line above is setup output, not Codex output, so the
        # terminal is the three-element form with no usage field.
        assert_session_transcript(
          session_id,
          true,
          {:turn_ended_with_error, session_id, {:output_limit_exceeded, 128, ""}}
        )

        refute File.exists?(Path.join(dir, "ran"))
      end
    )
  end

  test "failed turns still report the usage Codex already reported" do
    events = """
    printf '%s\\n' '{"type":"turn.started"}'
    printf '%s\\n' '{"type":"turn.completed","usage":{"input_tokens":120,"cached_input_tokens":100,"output_tokens":7}}'
    """

    usage = %{"input_tokens" => 120, "cached_input_tokens" => 100, "output_tokens" => 7}

    # A non-zero exit, and a turn with usage but no final agent message.
    for script <- [events <> "exit 7", events] do
      with_fake_codex(script, fn ->
        session_id =
          CodexAdapter.run(@issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: System.tmp_dir!()
          )

        assert_receive {:turn_ended_with_error, ^session_id, reason, %{"usage" => ^usage}}, 6_000
        assert match?({:parse_error, _}, reason) or reason =~ "Codex exited with status 7"
      end)
    end
  end

  test "an output-limit failure keeps usage completed by the chunk that crossed the limit" do
    started = ~s({"type":"turn.started"})

    completed =
      ~s({"type":"turn.completed","usage":{"input_tokens":120,"cached_input_tokens":100,"output_tokens":7}})

    # The relay passes limit + 1 bytes, so the usage event's closing brace is
    # the byte past the limit: only the over-limit chunk completes the event.
    limit = byte_size(started) + 1 + byte_size(completed) - 1

    with_fake_codex("printf '%s\\n' '#{started}' '#{completed}' 'more output'", fn ->
      session_id =
        CodexAdapter.run(@issue, "agent-1", self(),
          config: %{"timeout" => 5_000, "max_output_bytes" => limit},
          cwd: System.tmp_dir!()
        )

      assert_receive {:turn_ended_with_error, ^session_id,
                      {:output_limit_exceeded, ^limit, _tail},
                      %{
                        "usage" => %{
                          "input_tokens" => 120,
                          "cached_input_tokens" => 100,
                          "output_tokens" => 7
                        }
                      }},
                     6_000
    end)
  end

  test "redacts a run secret holding a quote or backslash from Codex's JSON error" do
    secret = ~s(pa"ss\\word-sentinel-0123)
    event = Jason.encode!(%{"type" => "error", "message" => "rate limit exceeded for #{secret}"})

    issue = %{@issue | id: Ecto.UUID.generate()}
    cwd = managed_checkout!(issue.id)

    context = %RuntimeContext{
      issue_id: issue.id,
      agent_id: "agent-1",
      adapter: :codex,
      adapter_config: %{},
      cwd: cwd,
      env: %{"DEPLOY_VALUE" => secret},
      secret_keys: ["DEPLOY_VALUE"]
    }

    with_fake_codex("printf '%s\\n' '#{event}'", fn ->
      session_id =
        CodexAdapter.run(issue, "agent-1", self(),
          config: %{"timeout" => 5_000},
          cwd: cwd,
          runtime_context: context
        )

      assert_receive {:turn_ended_with_error, ^session_id,
                      {:provider_failure, :rate_limited, snippet}},
                     6_000

      assert snippet =~ "rate limit exceeded for [REDACTED]"
      refute snippet =~ "word-sentinel"
    end)
  end

  test "a cancel queued ahead of Codex's buffered output still reports its usage" do
    gate = Path.join(System.tmp_dir!(), "cympho-codex-gate-#{System.unique_integer([:positive])}")
    sleep = System.find_executable("sleep") || "/bin/sleep"
    on_exit(fn -> File.rm(gate) end)

    script = """
    while [ ! -e #{gate} ]; do #{sleep} 0.01; done
    printf '%s\\n' '{"type":"turn.started"}'
    printf '%s\\n' '{"type":"turn.completed","usage":{"input_tokens":120,"cached_input_tokens":100,"output_tokens":7}}'
    exec #{sleep} 30
    """

    with_fake_codex(script, fn ->
      session_id =
        CodexAdapter.run(@issue, "agent-1", self(),
          config: %{"timeout" => 30_000},
          cwd: System.tmp_dir!()
        )

      assert_receive {:session_started, ^session_id}, 5_000
      assert {:ok, worker} = Cympho.AdapterSessions.owner(session_id)

      # Hold the worker so the cancel is queued ahead of the usage event.
      true = :erlang.suspend_process(worker)
      assert :ok = Cympho.AdapterSessions.cancel(session_id, :operator_stop)
      File.touch!(gate)

      assert eventually(
               fn ->
                 {:messages, messages} = Process.info(worker, :messages)
                 port_output(messages) =~ ~s("output_tokens":7}})
               end,
               400
             )

      true = :erlang.resume_process(worker)

      assert_receive {:turn_ended_with_error, ^session_id, {:cancelled, :operator_stop},
                      %{"usage" => %{"input_tokens" => 120, "output_tokens" => 7}}},
                     10_000
    end)
  end

  test "reports malformed JSON output" do
    with_fake_codex("echo not-json", fn ->
      session_id =
        CodexAdapter.run(@issue, "agent-1", self(),
          config: %{"timeout" => 5_000},
          cwd: System.tmp_dir!()
        )

      assert_receive {:session_started, ^session_id}, 3_000
      assert_receive {:turn_ended_with_error, ^session_id, {:parse_error, "not-json"}}, 6_000
    end)
  end

  test "reports empty output" do
    with_fake_codex("exit 0", fn ->
      session_id =
        CodexAdapter.run(@issue, "agent-1", self(),
          config: %{"timeout" => 5_000},
          cwd: System.tmp_dir!()
        )

      assert_receive {:session_started, ^session_id}, 3_000
      assert_receive {:turn_ended_with_error, ^session_id, :no_output}, 6_000
    end)
  end

  test "reports command timeout" do
    with_fake_codex("/bin/sleep 1", fn ->
      session_id =
        CodexAdapter.run(@issue, "agent-1", self(),
          config: %{"timeout" => 20},
          cwd: System.tmp_dir!()
        )

      assert_receive {:session_started, ^session_id}, 3_000
      assert_receive {:turn_ended_with_error, ^session_id, :timeout}, 3_000
    end)
  end

  test "cancellation reports terminal only after the Codex child exits" do
    root =
      Path.join(System.tmp_dir!(), "cympho-codex-terminal-#{System.unique_integer([:positive])}")

    marker = Path.join(root, "exited")
    pid_path = Path.join(root, "pid")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    with_fake_codex(
      """
      on_exit() { printf exited > #{marker}; exit 0; }
      trap on_exit TERM HUP INT
      printf '%s' "$$" > #{pid_path}
      printf 'ready\\n'
      while true; do :; done
      """,
      fn ->
        session_id =
          CodexAdapter.run(@issue, "agent-1", self(),
            config: %{"timeout" => 30_000},
            cwd: System.tmp_dir!()
          )

        assert_receive {:session_started, ^session_id}, 3_000
        assert_receive {:turn_progress, ^session_id, _progress}, 6_000
        child_pid = pid_path |> File.read!() |> String.to_integer()
        assert process_alive?(child_pid)

        assert :ok = Cympho.AdapterSessions.cancel(session_id, :terminal_order_test)

        assert_receive {:turn_ended_with_error, ^session_id, {:cancelled, :terminal_order_test}},
                       6_000

        refute process_alive?(child_pid)
      end
    )
  end

  test "does not pass arbitrary runtime environment values into Codex" do
    with_fake_codex(
      ~s(leaked=false; [ -n "$CUSTOM_FLAG" ] && leaked=true; printf '{"leaked":%s}\\n' "$leaked"),
      fn ->
        session_id =
          CodexAdapter.run(@issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            env: %{"CUSTOM_FLAG" => ~c"abc"},
            cwd: System.tmp_dir!()
          )

        assert_receive {:session_started, ^session_id}, 3_000
        assert_receive {:turn_completed, ^session_id, %{"leaked" => false}}, 6_000
      end
    )
  end

  test "uses codex exec JSONL mode and extracts the final agent message" do
    issue = %{
      id: "codex-permissions-#{System.unique_integer([:positive])}",
      project_id: "project-permissions",
      title: "Test issue",
      description: "Exercise the adapter."
    }

    workspace = Workspace.workspace_path(issue)
    configured_repo_url = "https://github.com/example/cympho-runtime.git"
    init_git_repo!(workspace, "git@github.com:example/cympho-runtime.git")
    on_exit(fn -> File.rm_rf!(workspace) end)

    codex_script =
      ~S'''
      prompt=$(/bin/cat)
      case "$prompt" in *"Workspace: /workspace"*) ;; *) echo "prompt missing sandbox workspace"; exit 9 ;; esac
      case "$prompt" in *"Workspace source: issue_workspace"*) ;; *) echo "prompt lost workspace source"; exit 9 ;; esac
      case "$prompt" in *'Workspace rule: the adapter cwd, `CYMPHO_WORKSPACE`, and `AGENT_HOME` point at the workspace above.'*) ;; *) echo "prompt missing sandbox env contract"; exit 9 ;; esac
      case "$prompt" in *"__HOST_WORKSPACE__"*) echo "host workspace leaked into prompt"; exit 9 ;; esac
      [ "$1" = "exec" ] || { echo "missing exec: $*"; exit 9; }
      case " $* " in *" --json "*) ;; *) echo "missing json: $*"; exit 9 ;; esac
      case " $* " in *" --sandbox "*) echo "unexpected legacy sandbox: $*"; exit 9 ;; esac
      case " $* " in *" --ignore-user-config "*) ;; *) echo "missing isolated config: $*"; exit 9 ;; esac
      case " $* " in *' approval_policy="never" '*) ;; *) echo "missing approval policy: $*"; exit 9 ;; esac
      case " $* " in *' default_permissions="cympho_issue_workspace" '*) ;; *) echo "missing permission selection: $*"; exit 9 ;; esac
      case " $* " in *' permissions.cympho_issue_workspace={extends=":workspace",filesystem={":workspace_roots"={".git"="write"}'*) ;; *) echo "missing issue permission profile: $*"; exit 9 ;; esac
      case " $* " in *' default_permissions="cympho_read_only_workspace" '*) echo "unexpected read-only permission profile: $*"; exit 9 ;; esac
      case " $* " in *'"/proc"="deny"'*) ;; *) echo "missing proc denial: $*"; exit 9 ;; esac
      case " $* " in *'trust_level="untrusted"'*) ;; *) echo "missing untrusted project override: $*"; exit 9 ;; esac
      case " $* " in *' projects={"/workspace"='*) ;; *) echo "missing sandbox workspace project: $*"; exit 9 ;; esac
      case " $* " in *' model_provider="cympho_runtime" '*) ;; *) echo "missing provider: $*"; exit 9 ;; esac
      case " $* " in *'model_providers.cympho_runtime={name="Cympho runtime",base_url="http://127.0.0.1:'*'/v1",wire_api="responses",auth={command="/usr/bin/printenv",args=["CYMPHO_PROVIDER_CAPABILITY"]'*) ;; *) echo "missing brokered command auth provider: $*"; exit 9 ;; esac
      case " $* " in *' shell_environment_policy={inherit="none"'*) ;; *) echo "missing safe shell environment: $*"; exit 9 ;; esac
      [ -z "$OPENAI_API_KEY" ] || { echo "runtime key leaked into Codex environment"; exit 9; }
      [ -n "$CYMPHO_PROVIDER_CAPABILITY" ] || { echo "missing broker capability"; exit 9; }
      [ "$CYMPHO_PROVIDER_CAPABILITY" != "runtime-test-key" ] || { echo "real key used as broker capability"; exit 9; }
      [ "$HOME" = "/home/codex" ] || { echo "HOME is not isolated: $HOME"; exit 9; }
      [ "$CODEX_HOME" = "/home/codex/.codex" ] || { echo "CODEX_HOME is not isolated: $CODEX_HOME"; exit 9; }
      [ "$CYMPHO_TEST_WORKSPACE_MOUNT" = "read-write" ] || { echo "standard workspace mount is not writable"; exit 9; }
      [ ! -e "$HOME/.config/gh" ] || { echo "host gh config is visible"; exit 9; }
      [ ! -e "$HOME/.ssh" ] || { echo "host ssh config is visible"; exit 9; }
      printf '%s\n' '{"type":"thread.started","thread_id":"thread-1"}'
      printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"CYMPHO_CODEX_OK"}}'
      printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":12,"output_tokens":3}}'
      '''
      |> String.replace("__HOST_WORKSPACE__", workspace)

    with_fake_codex(
      codex_script,
      fn ->
        session_id =
          CodexAdapter.run(issue, "agent-1", self(),
            config: %{
              "api_key" => "",
              "base_url" => "",
              "timeout" => 5_000,
              "model" => "gpt-5.6-terra"
            },
            env: %{
              "OPENAI_API_KEY" => "runtime-test-key",
              "OPENAI_BASE_URL" => "https://cli.llmotions.com/v1"
            },
            cwd: workspace,
            runtime_context: trusted_runtime_context(issue, workspace, configured_repo_url)
          )

        assert_receive {:session_started, ^session_id}, 3_000

        assert_receive {:turn_completed, ^session_id,
                        %{
                          "result" => "CYMPHO_CODEX_OK",
                          "usage" => %{"input_tokens" => 12, "output_tokens" => 3}
                        }},
                       6_000
      end
    )
  end

  test "uses a read-only permission profile and workspace bind in Plan and Ask modes" do
    configured_repo_url = "https://github.com/example/cympho-runtime.git"

    issues =
      Enum.map([:planning, :ask], fn mode ->
        issue = %{
          id: "codex-#{mode}-#{System.unique_integer([:positive])}",
          project_id: "project-#{mode}",
          title: "#{mode} issue",
          description: "Inspect the checkout without changing it.",
          work_mode: mode
        }

        workspace = Workspace.workspace_path(issue)
        init_git_repo!(workspace, "git@github.com:example/cympho-runtime.git")
        on_exit(fn -> File.rm_rf!(workspace) end)
        {issue, workspace}
      end)

    with_fake_codex(
      ~S'''
      case " $* " in *' default_permissions="cympho_read_only_workspace" '*) ;; *) echo "missing read-only permission selection: $*"; exit 9 ;; esac
      case " $* " in *' permissions.cympho_read_only_workspace={extends=":read-only",filesystem={":workspace_roots"={".git"="deny"}'*'network={enabled=true}'*) ;; *) echo "missing read-only permission profile: $*"; exit 9 ;; esac
      case " $* " in *' default_permissions="cympho_issue_workspace" '*|*' default_permissions="cympho_restricted_workspace" '*) echo "writable permission profile selected: $*"; exit 9 ;; esac
      [ "$CYMPHO_TEST_WORKSPACE_MOUNT" = "read-only" ] || { echo "workspace mount is not read-only"; exit 9; }
      printf '%s\n' '{"result":"READ_ONLY_WORK_MODE_OK"}'
      ''',
      fn ->
        Enum.each(issues, fn {issue, workspace} ->
          session_id =
            CodexAdapter.run(issue, "agent-1", self(),
              config: %{"timeout" => 5_000},
              cwd: workspace,
              runtime_context: trusted_runtime_context(issue, workspace, configured_repo_url)
            )

          assert_receive {:session_started, ^session_id}, 3_000

          assert_receive {:turn_completed, ^session_id, %{"result" => "READ_ONLY_WORK_MODE_OK"}},
                         6_000
        end)
      end
    )
  end

  test "only permits a context outside the canonical checkout off Linux" do
    issue = %{
      id: "codex-shared-#{System.unique_integer([:positive])}",
      project_id: "project-shared",
      title: "Test issue",
      description: "Exercise the adapter."
    }

    workspace = File.cwd!()
    configured_repo_url = "https://github.com/example/configured.git"

    with_fake_codex(
      ~S'''
      case " $* " in *' default_permissions="cympho_restricted_workspace" '*) ;; *) echo "missing restricted permission profile: $*"; exit 9 ;; esac
      case " $* " in *' permissions.cympho_restricted_workspace={extends=":workspace",filesystem={":workspace_roots"={".git"="deny"}'*'network={enabled=false}'*) ;; *) echo "missing offline restricted profile: $*"; exit 9 ;; esac
      case " $* " in *' default_permissions="cympho_issue_workspace" '*) echo "unexpected issue permission profile: $*"; exit 9 ;; esac
      printf '%s\n' '{"result":"SHARED_WORKSPACE_OK"}'
      ''',
      fn ->
        session_id =
          CodexAdapter.run(issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: workspace,
            runtime_context: trusted_runtime_context(issue, workspace, configured_repo_url)
          )

        if LocalSandbox.required?() do
          assert_workspace_refusal(session_id)
        else
          assert_receive {:session_started, ^session_id}, 3_000

          assert_receive {:turn_completed, ^session_id, %{"result" => "SHARED_WORKSPACE_OK"}},
                         6_000
        end
      end
    )
  end

  test "keeps workspace-write sandbox for a canonical plain directory without git metadata" do
    issue = %{
      id: "codex-plain-#{System.unique_integer([:positive])}",
      project_id: "project-plain",
      title: "Test issue",
      description: "Exercise the adapter."
    }

    workspace = Workspace.workspace_path(issue)
    configured_repo_url = "https://github.com/example/configured.git"
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf!(workspace) end)

    with_fake_codex(
      ~S'''
      case " $* " in *' default_permissions="cympho_restricted_workspace" '*) ;; *) echo "missing restricted permission profile: $*"; exit 9 ;; esac
      case " $* " in *' permissions.cympho_restricted_workspace={extends=":workspace",filesystem={":workspace_roots"={".git"="deny"}'*'network={enabled=false}'*) ;; *) echo "missing offline restricted profile: $*"; exit 9 ;; esac
      case " $* " in *' default_permissions="cympho_issue_workspace" '*) echo "unexpected issue permission profile: $*"; exit 9 ;; esac
      printf '%s\n' '{"result":"PLAIN_WORKSPACE_OK"}'
      ''',
      fn ->
        session_id =
          CodexAdapter.run(issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: workspace,
            runtime_context: trusted_runtime_context(issue, workspace, configured_repo_url)
          )

        assert_receive {:session_started, ^session_id}, 3_000
        assert_receive {:turn_completed, ^session_id, %{"result" => "PLAIN_WORKSPACE_OK"}}, 6_000
      end
    )
  end

  test "keeps workspace-write after a plain workspace creates its own git repository" do
    issue = %{
      id: "codex-self-git-#{System.unique_integer([:positive])}",
      project_id: "project-self-git",
      title: "Test issue",
      description: "Exercise the adapter."
    }

    workspace = Workspace.workspace_path(issue)
    init_git_repo!(workspace, "https://github.com/example/self-selected.git")
    on_exit(fn -> File.rm_rf!(workspace) end)

    with_fake_codex(
      ~S'''
      case " $* " in *' default_permissions="cympho_restricted_workspace" '*) ;; *) echo "missing restricted permission profile: $*"; exit 9 ;; esac
      case " $* " in *' permissions.cympho_restricted_workspace={extends=":workspace",filesystem={":workspace_roots"={".git"="deny"}'*'network={enabled=false}'*) ;; *) echo "missing offline restricted profile: $*"; exit 9 ;; esac
      case " $* " in *' default_permissions="cympho_issue_workspace" '*) echo "unexpected issue permission profile: $*"; exit 9 ;; esac
      printf '%s\n' '{"result":"SELF_CREATED_GIT_STAYS_CONTAINED"}'
      ''',
      fn ->
        session_id =
          CodexAdapter.run(issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: workspace
          )

        assert_receive {:session_started, ^session_id}, 3_000

        assert_receive {:turn_completed, ^session_id,
                        %{"result" => "SELF_CREATED_GIT_STAYS_CONTAINED"}},
                       6_000
      end
    )
  end

  test "keeps workspace-write when git origin does not match configured project repository" do
    issue = %{
      id: "codex-origin-mismatch-#{System.unique_integer([:positive])}",
      project_id: "project-origin-mismatch",
      title: "Test issue",
      description: "Exercise the adapter."
    }

    workspace = Workspace.workspace_path(issue)
    configured_repo_url = "https://github.com/example/configured.git"
    init_git_repo!(workspace, "https://github.com/example/attacker-selected.git")
    on_exit(fn -> File.rm_rf!(workspace) end)

    with_fake_codex(
      ~S'''
      case " $* " in *' default_permissions="cympho_restricted_workspace" '*) ;; *) echo "missing restricted permission profile: $*"; exit 9 ;; esac
      case " $* " in *' permissions.cympho_restricted_workspace={extends=":workspace",filesystem={":workspace_roots"={".git"="deny"}'*'network={enabled=false}'*) ;; *) echo "missing offline restricted profile: $*"; exit 9 ;; esac
      case " $* " in *' default_permissions="cympho_issue_workspace" '*) echo "unexpected issue permission profile: $*"; exit 9 ;; esac
      printf '%s\n' '{"result":"MISMATCHED_ORIGIN_STAYS_CONTAINED"}'
      ''',
      fn ->
        session_id =
          CodexAdapter.run(issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: workspace,
            runtime_context: trusted_runtime_context(issue, workspace, configured_repo_url)
          )

        assert_receive {:session_started, ^session_id}, 3_000

        assert_receive {:turn_completed, ^session_id,
                        %{"result" => "MISMATCHED_ORIGIN_STAYS_CONTAINED"}},
                       6_000
      end
    )
  end

  test "falls back to workspace-write when a previously matching origin is changed" do
    issue = %{
      id: "codex-origin-changed-#{System.unique_integer([:positive])}",
      project_id: "project-origin-changed",
      title: "Test issue",
      description: "Exercise the adapter."
    }

    workspace = Workspace.workspace_path(issue)
    configured_repo_url = "https://github.com/example/configured.git"
    init_git_repo!(workspace, "git@github.com:example/configured.git")
    runtime_context = trusted_runtime_context(issue, workspace, configured_repo_url)
    on_exit(fn -> File.rm_rf!(workspace) end)

    with_fake_codex(
      ~S'''
      case " $* " in *" --sandbox "*) echo "unexpected legacy sandbox: $*"; exit 9 ;; esac
      case " $* " in *' default_permissions="cympho_issue_workspace" '*) ;; *) echo "missing issue permission profile: $*"; exit 9 ;; esac
      printf '%s\n' '{"result":"MATCHING_ORIGIN_USES_CUSTOM_PERMISSIONS"}'
      ''',
      fn ->
        session_id =
          CodexAdapter.run(issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: workspace,
            runtime_context: runtime_context
          )

        assert_receive {:session_started, ^session_id}, 3_000

        assert_receive {:turn_completed, ^session_id,
                        %{"result" => "MATCHING_ORIGIN_USES_CUSTOM_PERMISSIONS"}},
                       6_000
      end
    )

    assert {_output, 0} =
             System.cmd(
               "git",
               ["remote", "set-url", "origin", "git@github.com:example/changed.git"],
               cd: workspace
             )

    with_fake_codex(
      ~S'''
      case " $* " in *' default_permissions="cympho_restricted_workspace" '*) ;; *) echo "missing restricted permission profile: $*"; exit 9 ;; esac
      case " $* " in *' permissions.cympho_restricted_workspace={extends=":workspace",filesystem={":workspace_roots"={".git"="deny"}'*'network={enabled=false}'*) ;; *) echo "missing offline restricted profile: $*"; exit 9 ;; esac
      case " $* " in *' default_permissions="cympho_issue_workspace" '*) echo "unexpected issue permission profile: $*"; exit 9 ;; esac
      printf '%s\n' '{"result":"CHANGED_ORIGIN_STAYS_CONTAINED"}'
      ''',
      fn ->
        session_id =
          CodexAdapter.run(issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: workspace,
            runtime_context: runtime_context
          )

        assert_receive {:session_started, ^session_id}, 3_000

        assert_receive {:turn_completed, ^session_id,
                        %{"result" => "CHANGED_ORIGIN_STAYS_CONTAINED"}},
                       6_000
      end
    )
  end

  for {name, oversized?} <- [{"a GitHub HTTPS origin", false}, {"an oversized origin", true}] do
    test "sets Git transport and permissions for #{name}" do
      oversized? = unquote(oversized?)

      issue = %{
        id: Ecto.UUID.generate(),
        project_id: Ecto.UUID.generate(),
        title: "Test issue",
        description: "Exercise Git transport."
      }

      workspace = managed_checkout!(issue.id)
      repo = if oversized?, do: String.duplicate("a", 17 * 1024), else: "sample.git"
      origin = "https://github.com/example/#{repo}"
      init_git_repo!(workspace, origin)
      context = trusted_runtime_context(issue, workspace, origin)

      with_fake_codex(~S(printf '%s\n' '{"result":"ok"}'), true, fn dir ->
        session =
          CodexAdapter.run(issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: workspace,
            runtime_context: context
          )

        try do
          assert_receive {:turn_completed, ^session, %{"result" => "ok"}}, 6_000
          argv = probe_argv(dir)

          env =
            for ["--setenv", key, value] <- Enum.chunk_every(argv, 3, 1, :discard),
                into: %{},
                do: {key, value}

          git = Map.take(env, ["GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_2", "GIT_CONFIG_VALUE_2"])
          permissions = Enum.find(argv, &String.starts_with?(&1, "default_permissions="))

          if oversized? do
            assert {git, permissions} ==
                     {%{"GIT_CONFIG_COUNT" => "2"},
                      ~s(default_permissions="cympho_restricted_workspace")}
          else
            assert {git, permissions} ==
                     {%{
                        "GIT_CONFIG_COUNT" => "3",
                        "GIT_CONFIG_KEY_2" => "url.git@github.com:example/sample.git.insteadOf",
                        "GIT_CONFIG_VALUE_2" => origin
                      }, ~s(default_permissions="cympho_issue_workspace")}
          end
        after
          AdapterSessions.wait_for_exit(session)
        end
      end)
    end
  end

  test "keeps workspace-write sandbox when git metadata is a symlink" do
    issue = %{
      id: "codex-git-symlink-#{System.unique_integer([:positive])}",
      project_id: "project-git-symlink",
      title: "Test issue",
      description: "Exercise the adapter."
    }

    workspace = Workspace.workspace_path(issue)
    configured_repo_url = "https://github.com/example/configured.git"

    git_target =
      Path.join(
        System.tmp_dir!(),
        "cympho-codex-git-target-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(workspace)
    File.mkdir_p!(git_target)
    File.ln_s!(git_target, Path.join(workspace, ".git"))

    on_exit(fn ->
      File.rm_rf!(workspace)
      File.rm_rf!(git_target)
    end)

    with_fake_codex(
      ~S'''
      case " $* " in *' default_permissions="cympho_restricted_workspace" '*) ;; *) echo "missing restricted permission profile: $*"; exit 9 ;; esac
      case " $* " in *' permissions.cympho_restricted_workspace={extends=":workspace",filesystem={":workspace_roots"={".git"="deny"}'*'network={enabled=false}'*) ;; *) echo "missing offline restricted profile: $*"; exit 9 ;; esac
      case " $* " in *' default_permissions="cympho_issue_workspace" '*) echo "unexpected issue permission profile: $*"; exit 9 ;; esac
      printf '%s\n' '{"result":"GIT_SYMLINK_GUARD_OK"}'
      ''',
      fn ->
        session_id =
          CodexAdapter.run(issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: workspace,
            runtime_context: trusted_runtime_context(issue, workspace, configured_repo_url)
          )

        assert_receive {:session_started, ^session_id}, 3_000

        assert_receive {:turn_completed, ^session_id, %{"result" => "GIT_SYMLINK_GUARD_OK"}},
                       6_000
      end
    )
  end

  test "refuses to run when the canonical workspace is a symlink" do
    issue = %{
      id: "codex-symlink-#{System.unique_integer([:positive])}",
      project_id: "project-workspace-symlink",
      title: "Test issue",
      description: "Exercise the adapter."
    }

    workspace = Workspace.workspace_path(issue)
    configured_repo_url = "https://github.com/example/configured.git"

    target =
      Path.join(
        System.tmp_dir!(),
        "cympho-codex-symlink-target-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.dirname(workspace))
    File.mkdir_p!(target)
    File.ln_s!(target, workspace)

    on_exit(fn ->
      File.rm(workspace)
      File.rm_rf!(target)
    end)

    with_fake_codex(
      ~S'''
      case " $* " in *' default_permissions="cympho_restricted_workspace" '*) ;; *) echo "missing restricted permission profile: $*"; exit 9 ;; esac
      case " $* " in *' permissions.cympho_restricted_workspace={extends=":workspace",filesystem={":workspace_roots"={".git"="deny"}'*'network={enabled=false}'*) ;; *) echo "missing offline restricted profile: $*"; exit 9 ;; esac
      case " $* " in *' default_permissions="cympho_issue_workspace" '*) echo "unexpected issue permission profile: $*"; exit 9 ;; esac
      printf '%s\n' '{"result":"SYMLINK_GUARD_OK"}'
      ''',
      fn ->
        session_id =
          CodexAdapter.run(issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: workspace,
            runtime_context: trusted_runtime_context(issue, workspace, configured_repo_url)
          )

        if LocalSandbox.required?() do
          assert_workspace_refusal(session_id)
        else
          assert_receive {:turn_ended_with_error, ^session_id, reason}, 6_000
          assert reason =~ "Codex workspace must be a direct, existing directory"
          refute_receive {:session_started, ^session_id}, 100
        end
      end
    )
  end

  test "only permits a nested checkout for a traversal-shaped issue id off Linux" do
    issue = %{
      id: "#{Ecto.UUID.generate()}/nested/../checkout",
      project_id: "project-traversal",
      title: "Test issue",
      description: "Exercise the adapter."
    }

    workspace = Workspace.workspace_path(issue)
    configured_repo_url = "https://github.com/example/configured.git"
    [id | _] = String.split(issue.id, "/")
    leaf = managed_checkout!(id)
    File.mkdir!(Path.join(leaf, "nested"))
    File.mkdir!(Path.join(leaf, "checkout"))

    with_fake_codex(
      ~S'''
      case " $* " in *' default_permissions="cympho_restricted_workspace" '*) ;; *) echo "missing restricted permission profile: $*"; exit 9 ;; esac
      case " $* " in *' permissions.cympho_restricted_workspace={extends=":workspace",filesystem={":workspace_roots"={".git"="deny"}'*'network={enabled=false}'*) ;; *) echo "missing offline restricted profile: $*"; exit 9 ;; esac
      case " $* " in *' default_permissions="cympho_issue_workspace" '*) echo "unexpected issue permission profile: $*"; exit 9 ;; esac
      printf '%s\n' '{"result":"TRAVERSAL_GUARD_OK"}'
      ''',
      fn ->
        session_id =
          CodexAdapter.run(issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: workspace,
            runtime_context: trusted_runtime_context(issue, workspace, configured_repo_url)
          )

        if LocalSandbox.required?() do
          assert_workspace_refusal(session_id)
        else
          assert_receive {:session_started, ^session_id}, 3_000

          assert_receive {:turn_completed, ^session_id, %{"result" => "TRAVERSAL_GUARD_OK"}},
                         6_000
        end
      end
    )
  end

  for {mode, git_transport?} <- [
        {:standard, false},
        {:standard, true},
        {:planning, false},
        {:ask, true}
      ] do
    test "preserves complete bubblewrap argv in #{mode} mode with Git transport #{git_transport?}" do
      mode = unquote(mode)
      git_transport? = unquote(git_transport?)

      with_fake_codex(~S(printf '%s\n' '{"result":"ARGV_CAPTURED"}'), true, fn dir ->
        workspace = Path.join(dir, "work space")
        File.mkdir!(workspace)
        assert {real_workspace, 0} = System.cmd("/bin/sh", ["-c", "pwd -P"], cd: workspace)
        real_workspace = String.trim_trailing(real_workspace, "\n")

        with_git_transport(dir, git_transport?, fn ->
          session_id =
            CodexAdapter.run(Map.put(@issue, :work_mode, mode), "agent-1", self(),
              config: %{
                "base_url" => "https://127.0.0.1:1/v1",
                "api_key" => "test-only-provider-key",
                "model" => "test-model",
                "timeout" => 5_000
              },
              budgeted_prompt: "Capture argv.",
              env: %{"CYMPHO_RUN_ID" => "run with spaces"},
              cwd: workspace
            )

          assert_receive {:session_started, ^session_id}, 3_000
          assert_receive {:turn_completed, ^session_id, %{"result" => "ARGV_CAPTURED"}}, 6_000

          {"", argv} =
            dir
            |> Path.join("bwrap.argv")
            |> File.read!()
            |> :binary.split(<<0>>, [:global])
            |> List.pop_at(-1)

          assert normalize_bwrap_argv(argv) ==
                   expected_bwrap_argv(dir, real_workspace, mode, git_transport?)
        end)
      end)
    end
  end

  test "passes a known reasoning effort as a -c override after the model" do
    for {effort, expected} <- [
          {"high", ["-c", ~s(model_reasoning_effort="high")]},
          {"", []},
          {"ultra", []}
        ] do
      with_fake_codex(~S(printf '%s\n' '{"result":"ARGV_CAPTURED"}'), true, fn dir ->
        workspace = Path.join(dir, "work")
        File.mkdir!(workspace)

        session_id =
          CodexAdapter.run(@issue, "agent-1", self(),
            config: %{
              "base_url" => "https://127.0.0.1:1/v1",
              "api_key" => "test-only-provider-key",
              "model" => "test-model",
              "reasoning_effort" => effort,
              "timeout" => 5_000
            },
            budgeted_prompt: "Capture argv.",
            cwd: workspace
          )

        assert_receive {:turn_completed, ^session_id, %{"result" => "ARGV_CAPTURED"}}, 6_000

        argv =
          dir |> Path.join("bwrap.argv") |> File.read!() |> :binary.split(<<0>>, [:global])

        tail = argv |> Enum.drop_while(&(&1 != "--model")) |> Enum.take(3 + length(expected))
        assert tail == ["--model", "test-model"] ++ expected ++ ["--skip-git-repo-check"]
        refute Enum.any?(argv, &String.contains?(&1, "model_reasoning_effort=\"ultra\""))
      end)
    end
  end

  test "only binds the managed checkout for a sandboxed run with a runtime context" do
    issue = %{@issue | id: Ecto.UUID.generate()}
    cwd = managed_checkout!(issue.id)
    other_id = Ecto.UUID.generate()
    other_cwd = managed_checkout!(other_id)
    child = Path.join(cwd, "child")
    File.mkdir!(child)
    root = Workspace.workspace_root()

    context = %RuntimeContext{
      issue_id: issue.id,
      agent_id: "agent-1",
      adapter: :codex,
      adapter_config: %{},
      cwd: cwd
    }

    {:ok, real_cwd} = Bubblewrap.realpath(cwd)

    with_fake_codex(~S(printf '%s\n' '{"result":"ok"}'), true, fn dir ->
      argv_path = Path.join(dir, "bwrap.argv")

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        session = CodexAdapter.run(issue, "agent-1", self(), cwd: cwd, runtime_context: context)
        assert_receive {:session_started, ^session}, 3_000
        assert_receive {:turn_completed, ^session, %{"result" => "ok"}}, 6_000
        argv = argv_path |> File.read!() |> :binary.split(<<0>>, [:global])
        assert ["--bind", real_cwd, "/workspace"] in Enum.chunk_every(argv, 3, 1, :discard)
        File.rm!(argv_path)

        for {selected, supplied} <- [
              {other_cwd, %{context | issue_id: other_id, cwd: other_cwd}},
              {child, context},
              {child, %{context | cwd: child}},
              {root, %{context | cwd: root}},
              {other_cwd, %{context | cwd: other_cwd}},
              {cwd, %{cwd: cwd}}
            ] do
          session =
            CodexAdapter.run(issue, "agent-1", self(), cwd: selected, runtime_context: supplied)

          assert_workspace_refusal(session)
          refute File.exists?(argv_path)
        end

        session = CodexAdapter.run(issue, "agent-1", self(), cwd: child)
        assert_receive {:session_started, ^session}, 3_000
        assert_receive {:turn_completed, ^session, %{"result" => "ok"}}, 6_000
        argv = argv_path |> File.read!() |> :binary.split(<<0>>, [:global])

        assert ["--bind", Path.join(real_cwd, "child"), "/workspace"] in Enum.chunk_every(
                 argv,
                 3,
                 1,
                 :discard
               )
      end
    end)
  end

  # Collects every message for one session in arrival order until its terminal
  # message, waits for the worker to exit, and requires no further message for
  # the session. Progress reports may carry only the byte and chunk counters.
  defp assert_session_transcript(session_id, started?, terminal) do
    try do
      messages =
        collect_session_messages(
          session_id,
          System.monotonic_time(:millisecond) + 6_000,
          []
        )

      normalized =
        Enum.map(messages, fn
          {:turn_progress, ^session_id, progress} ->
            assert progress |> Map.keys() |> Enum.sort() == [:bytes, :chunks]
            assert is_integer(progress.bytes) and progress.bytes >= 0
            assert is_integer(progress.chunks) and progress.chunks >= 1
            {:turn_progress, session_id, :counters}

          message ->
            message
        end)

      assert :ok = AdapterSessions.wait_for_exit(session_id)

      receive do
        message
        when is_tuple(message) and tuple_size(message) >= 2 and
               elem(message, 1) == session_id ->
          flunk("unexpected message after the session exited: #{inspect(message)}")
      after
        0 -> :ok
      end

      if started? do
        assert [{:session_started, ^session_id} | rest] = normalized
        assert List.last(rest) == terminal

        assert Enum.all?(
                 Enum.drop(rest, -1),
                 &match?({:turn_progress, ^session_id, :counters}, &1)
               )
      else
        assert normalized == [terminal]
      end
    after
      assert AdapterSessions.cancel_and_wait(session_id, :test_cleanup, 5_000) == :ok,
             "session #{inspect(session_id)} did not exit during cleanup"
    end
  end

  defp collect_session_messages(session_id, deadline_ms, acc) do
    remaining = deadline_ms - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      flunk("timed out waiting for session to end; received #{inspect(Enum.reverse(acc))}")
    end

    receive do
      {:turn_ended_with_error, ^session_id, _reason} = message ->
        Enum.reverse([message | acc])

      {:turn_ended_with_error, ^session_id, _reason, _usage} = message ->
        Enum.reverse([message | acc])

      {:turn_completed, ^session_id, _output} = message ->
        Enum.reverse([message | acc])

      message
      when is_tuple(message) and tuple_size(message) >= 2 and
             elem(message, 1) == session_id ->
        collect_session_messages(session_id, deadline_ms, [message | acc])
    after
      remaining ->
        flunk("timed out waiting for session to end; received #{inspect(Enum.reverse(acc))}")
    end
  end

  defp assert_workspace_refusal(session) do
    assert_receive {:turn_ended_with_error, ^session, :local_workspace_unavailable}, 6_000
    assert :ok = AdapterSessions.wait_for_exit(session)
    refute_received {:session_started, ^session}
  end

  describe "probe/3" do
    test "the probe worker is not linked to the caller" do
      deadline = System.monotonic_time(:millisecond) + 5_000

      assert {pid, {:links, links}} =
               CodexAdapter.with_probe_worker(deadline, fn _workspace, _deadline, _owner ->
                 {self(), Process.info(self(), :links)}
               end)

      refute pid == self()
      refute self() in links
    end

    test "runs an isolated read-only check without a session or admission claim" do
      with_probe_codex(probe_answer(), fn dir ->
        with_git_transport(dir, true, fn ->
          Application.delete_env(:cympho, :openai_api_key)

          with_mocks [
            {AdapterSessions, [:passthrough], []},
            {RuntimeAdmission, [:passthrough], []},
            {ProviderProxy, [:passthrough], []}
          ] do
            assert :ok = CodexAdapter.probe("Probe prompt", "probe-model", [])
            assert_probe_reaped(dir)

            refute :meck.called(AdapterSessions, :spawn_registered, :_)
            refute :meck.called(AdapterSessions, :local_process_started, :_)
            refute :meck.called(RuntimeAdmission, :checkout, :_)
            refute :meck.called(RuntimeAdmission, :local_process_started, :_)

            start_opts =
              for {_, {ProviderProxy, :start, [opts]}, _} <- :meck.history(ProviderProxy),
                  do: opts

            assert [opts] = start_opts
            assert opts[:upstream_base_url] == "https://api.openai.com/v1"
            assert opts[:api_key] == "synthetic-openai-os-key"
          end

          argv = probe_argv(dir)

          assert [
                   "--model",
                   "probe-model",
                   "--skip-git-repo-check",
                   "--color",
                   "never",
                   "--json",
                   "-"
                 ] ==
                   Enum.take(argv, -7)

          assert "--ignore-user-config" in argv
          assert ~s(default_permissions="cympho_read_only_workspace") in argv
          refute "--sandbox" in argv
          refute "Probe prompt" in argv
          assert "CYMPHO_PROVIDER_CAPABILITY" in argv

          for value <- [
                "test-only-provider-key",
                "synthetic-openai-os-key",
                "SSH_AUTH_SOCK",
                "GIT_SSH_COMMAND",
                "GIT_CONFIG_COUNT",
                Path.join(dir, "ssh.sock"),
                Path.join(dir, "known_hosts")
              ] do
            refute Enum.any?(argv, &String.contains?(&1, value))
          end

          assert File.read!(Path.join(dir, "probe.env-presence")) == ""
          assert File.read!(Path.join(dir, "probe.stdin")) == "Probe prompt\n"
          assert File.read!(Path.join(dir, "probe.workspace-mode")) =~ ~r/^drwx------/
          assert File.read!(Path.join(dir, "probe.workspace")) == ""
          refute_received {:session_started, _}
          refute_received {:turn_progress, _, _}
        end)
      end)
    end

    test "the application key stays in the proxy" do
      with_probe_codex(probe_answer(), fn dir ->
        with_mock ProviderProxy, [:passthrough], [] do
          assert :ok = CodexAdapter.probe("Probe prompt", nil, [])

          assert [opts] =
                   for(
                     {_, {ProviderProxy, :start, [opts]}, _} <- :meck.history(ProviderProxy),
                     do: opts
                   )

          assert opts[:api_key] == "test-only-provider-key"
        end

        for value <- ["test-only-provider-key", "synthetic-openai-os-key"] do
          refute Enum.any?(probe_argv(dir), &String.contains?(&1, value))
        end

        assert File.read!(Path.join(dir, "probe.env-presence")) == ""
      end)
    end

    test "checks for a server key before starting bubblewrap" do
      with_probe_codex(probe_answer(), fn dir ->
        original = System.get_env("OPENAI_API_KEY")
        System.delete_env("OPENAI_API_KEY")
        Application.delete_env(:cympho, :openai_api_key)

        try do
          assert {:error, :missing_prerequisites} = CodexAdapter.probe("Probe prompt", nil, [])
          refute File.exists?(Path.join(dir, "bwrap.argv"))
        after
          if original, do: System.put_env("OPENAI_API_KEY", original)
        end
      end)
    end

    test "requires a final agent message and returns only safe tags for failures" do
      for {body, reason} <- [
            {probe_answer(""), :no_answer},
            {~S(printf '%s\n' '{"result":"not an agent message"}'), :no_answer},
            {"printf 'synthetic private output'; exit 1", :exited_nonzero},
            {"printf 'quota exceeded\\n'; " <> probe_answer(), :answer_failed}
          ] do
        with_probe_codex(body, fn dir ->
          assert {:error, ^reason} = CodexAdapter.probe("Probe prompt", nil, [])
          assert_probe_reaped(dir)
        end)
      end
    end

    test "the deadline reaps the CLI and stops the proxy" do
      with_probe_codex("exec /bin/sleep 30", fn dir ->
        assert {:error, :timeout} = CodexAdapter.probe("Probe prompt", nil, timeout_ms: 3_000)
        assert_probe_reaped(dir)
      end)
    end

    test "owner death reaps the CLI and stops the proxy" do
      with_probe_codex("exec /bin/sleep 30", fn dir ->
        caller = spawn(fn -> CodexAdapter.probe("Probe prompt", nil, timeout_ms: 20_000) end)

        try do
          assert eventually(fn ->
                   match?({:ok, <<_, _::binary>>}, File.read(Path.join(dir, "probe.pid")))
                 end)

          Process.exit(caller, :kill)
          assert_probe_reaped(dir, &eventually/1)
        after
          Process.exit(caller, :kill)
        end
      end)
    end
  end

  defp with_probe_codex(body, fun) do
    with_fake_codex(
      ~S"""
      dir=${0%/*}
      /bin/cat > "$dir/probe.stdin"
      printf '%s\n' "$$" > "$dir/probe.pid"
      """ <> body,
      true,
      fn dir ->
        bwrap = Path.join(dir, "bwrap")

        capture = ~S"""
        dir=${0%/*}
        {
          if /usr/bin/env | /usr/bin/grep -Fq -e test-only-provider-key -e synthetic-openai-os-key -e SSH_AUTH_SOCK -e GIT_SSH_COMMAND -e GIT_CONFIG_COUNT -e "$dir/ssh.sock" -e "$dir/known_hosts"; then
            printf 'present\n'
          fi
        } > "$dir/probe.env-presence"
        printf '%s' "$CYMPHO_PROMPT_FILE" > "$dir/probe.prompt-path"
        for arg; do
          if [ "$arg" = /workspace ] && [ "$flag" = --ro-bind ]; then
            /bin/ls -ld "$before" > "$dir/probe.workspace-mode"
            /bin/ls -A "$before" > "$dir/probe.workspace"
            break
          fi
          flag=$before
          before=$arg
        done
        """

        [shebang, script] = String.split(File.read!(bwrap), "\n", parts: 2)
        File.write!(bwrap, shebang <> "\n" <> capture <> script)

        env = %{
          "OPENAI_BASE_URL" => "https://127.0.0.1:1/v1",
          "OPENAI_API_KEY" => "synthetic-openai-os-key"
        }

        original = Map.new(env, fn {key, _value} -> {key, System.get_env(key)} end)
        System.put_env(env)

        try do
          fun.(dir)
        after
          Enum.each(original, fn
            {key, nil} -> System.delete_env(key)
            {key, value} -> System.put_env(key, value)
          end)
        end
      end
    )
  end

  defp probe_argv(dir) do
    dir
    |> Path.join("bwrap.argv")
    |> File.read!()
    |> :binary.split(<<0>>, [:global])
    |> Enum.drop(-1)
  end

  defp probe_answer(text \\ "ready") do
    "printf '%s\\n' '{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"#{text}\"}}'"
  end

  defp assert_probe_reaped(dir, poller \\ fn check -> check.() end) do
    argv = probe_argv(dir)

    assert ["--ro-bind", workspace, "/workspace"] =
             Enum.find(
               Enum.chunk_every(argv, 3, 1, :discard),
               &match?(["--ro-bind", _, "/workspace"], &1)
             )

    assert [_, port] =
             Regex.run(~r|base_url="http://127\.0\.0\.1:(\d+)/v1"|, Enum.join(argv, " "))

    pid = dir |> Path.join("probe.pid") |> File.read!() |> String.trim() |> String.to_integer()
    prompt_dir = dir |> Path.join("probe.prompt-path") |> File.read!() |> Path.dirname()

    assert poller.(fn ->
             not File.exists?(workspace) and not File.exists?(prompt_dir) and
               not probe_process_alive?(pid)
           end)

    assert {:error, :econnrefused} =
             :gen_tcp.connect({127, 0, 0, 1}, String.to_integer(port), [], 200)
  end

  defp probe_process_alive?(pid) do
    # An exited child may still have a PID while its new parent reaps it.
    case System.cmd("/bin/ps", ["-o", "state=", "-p", Integer.to_string(pid)]) do
      {state, 0} -> not String.starts_with?(String.trim(state), ["Z", "X", "x"])
      {"", 1} -> false
    end
  end

  defp with_git_transport(dir, enabled?, fun) do
    socket_path = Path.join(dir, "ssh.sock")
    known_hosts = Path.join(dir, "known_hosts")
    ssh_var = "CYMPHO_CODEX_SSH_AUTH_SOCK"
    hosts_var = "CYMPHO_CODEX_KNOWN_HOSTS"
    original = [{ssh_var, System.get_env(ssh_var)}, {hosts_var, System.get_env(hosts_var)}]

    socket =
      if enabled? do
        assert {:ok, socket} = :socket.open(:local, :stream)
        assert :ok = :socket.bind(socket, %{family: :local, path: socket_path})
        File.write!(known_hosts, "# Test known hosts\n")
        socket
      end

    try do
      if enabled? do
        System.put_env([{ssh_var, socket_path}, {hosts_var, known_hosts}])
      else
        System.delete_env(ssh_var)
        System.delete_env(hosts_var)
      end

      fun.()
    after
      if socket, do: :socket.close(socket)

      Enum.each(original, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end
  end

  defp normalize_bwrap_argv(argv) do
    {before, ["CYMPHO_PROVIDER_CAPABILITY", capability | after_capability]} =
      Enum.split_while(argv, &(&1 != "CYMPHO_PROVIDER_CAPABILITY"))

    assert List.last(before) == "--setenv"
    assert capability != ""

    {before_provider, [provider | after_provider]} =
      Enum.split_while(
        after_capability,
        &(not String.starts_with?(&1, "model_providers.cympho_runtime="))
      )

    port_pattern = ~r|(?<=base_url="http://127\.0\.0\.1:)[0-9]+(?=/v1")|
    assert [port] = Regex.run(port_pattern, provider)
    assert port != ""
    provider = Regex.replace(port_pattern, provider, "<port>", global: false)

    before ++
      ["CYMPHO_PROVIDER_CAPABILITY", "<capability>"] ++
      before_provider ++ [provider | after_provider]
  end

  defp expected_bwrap_argv(dir, workspace, mode, git_transport?) do
    {ssh_command, ssh_env, git_mounts} =
      if git_transport? do
        {
          [
            {"GIT_SSH_COMMAND",
             "/usr/bin/ssh -F /dev/null -o IdentityAgent=/run/cympho/ssh-agent.sock -o UserKnownHostsFile=/run/cympho/known_hosts -o StrictHostKeyChecking=yes"}
          ],
          [{"SSH_AUTH_SOCK", "/run/cympho/ssh-agent.sock"}],
          [
            "--bind",
            Path.join(Path.dirname(workspace), "ssh.sock"),
            "/run/cympho/ssh-agent.sock",
            "--ro-bind",
            Path.join(Path.dirname(workspace), "known_hosts"),
            "/run/cympho/known_hosts"
          ]
        }
      else
        {[], [], []}
      end

    env =
      [
        {"AGENT_HOME", "/workspace"},
        {"CODEX_HOME", "/home/codex/.codex"},
        {"CYMPHO_PROVIDER_CAPABILITY", "<capability>"},
        {"CYMPHO_RUN_ID", "run with spaces"},
        {"CYMPHO_WORKSPACE", "/workspace"},
        {"GIT_ALLOW_PROTOCOL", "https:ssh"},
        {"GIT_AUTHOR_EMAIL", "cympho@llmotions.com"},
        {"GIT_AUTHOR_NAME", "Cympho Agent"},
        {"GIT_COMMITTER_EMAIL", "cympho@llmotions.com"},
        {"GIT_COMMITTER_NAME", "Cympho Agent"},
        {"GIT_CONFIG_COUNT", "2"},
        {"GIT_CONFIG_GLOBAL", "/dev/null"},
        {"GIT_CONFIG_KEY_0", "credential.helper"},
        {"GIT_CONFIG_KEY_1", "protocol.ext.allow"},
        {"GIT_CONFIG_NOSYSTEM", "1"},
        {"GIT_CONFIG_VALUE_0", ""},
        {"GIT_CONFIG_VALUE_1", "never"},
        {"GIT_PROTOCOL_FROM_USER", "0"}
      ] ++
        ssh_command ++
        [
          {"GIT_TERMINAL_PROMPT", "0"},
          {"HOME", "/home/codex"},
          {"LANG", "C.UTF-8"},
          {"LC_ALL", "C.UTF-8"},
          {"LOGNAME", "cympho"},
          {"PATH", "/usr/local/bin:/usr/bin:/bin"},
          {"SHELL", "/bin/sh"}
        ] ++ ssh_env ++ [{"TERM", "dumb"}, {"TMPDIR", "/tmp"}, {"USER", "cympho"}]

    shell_set =
      for {key, value} <- env, key != "CYMPHO_PROVIDER_CAPABILITY" do
        ~s("#{key}"="#{value}")
      end
      |> Enum.join(",")

    usr_links =
      for name <- ["bin", "sbin", "lib", "lib64"], File.dir?("/usr/#{name}") do
        ["--symlink", "usr/#{name}", "/#{name}"]
      end

    etc_paths = ~w(/etc/resolv.conf /etc/hosts /etc/nsswitch.conf /etc/passwd /etc/group
                   /etc/ssl/certs /etc/ssl/openssl.cnf /etc/ld.so.cache /etc/localtime)
    etc_binds = for path <- etc_paths, File.exists?(path), do: ["--ro-bind", path, path]

    {bind, default_permissions, profile} =
      if mode == :standard do
        {"--bind", ~s(default_permissions="cympho_restricted_workspace"),
         ~s(permissions.cympho_restricted_workspace={extends=":workspace",filesystem={":workspace_roots"={".git"="deny"},"/proc"="deny"},network={enabled=false}})}
      else
        {"--ro-bind", ~s(default_permissions="cympho_read_only_workspace"),
         ~s(permissions.cympho_read_only_workspace={extends=":read-only",filesystem={":workspace_roots"={".git"="deny"},"/proc"="deny"},network={enabled=false}})}
      end

    ~w(--die-with-parent --new-session --unshare-user --unshare-ipc --unshare-pid --unshare-uts
       --unshare-cgroup-try --share-net --cap-drop ALL --clearenv) ++
      Enum.flat_map(env, fn {key, value} -> ["--setenv", key, value] end) ++
      ~w(--ro-bind /usr /usr) ++
      List.flatten(usr_links) ++
      ~w(--dev /dev --tmpfs /tmp --tmpfs /home --dir /home/codex --dir /home/codex/.codex
         --tmpfs /run --dir /run/cympho --proc /proc --dir /etc --dir /etc/ssl) ++
      List.flatten(etc_binds) ++
      ["--dir", "/workspace", bind, workspace, "/workspace"] ++
      git_mounts ++
      [
        "--chdir",
        "/workspace",
        "--",
        Path.join(dir, "codex"),
        "exec",
        "--ignore-user-config",
        "-c",
        ~s(model_provider="cympho_runtime"),
        "-c",
        ~s(model_providers.cympho_runtime={name="Cympho runtime",base_url="http://127.0.0.1:<port>/v1",wire_api="responses",auth={command="/usr/bin/printenv",args=["CYMPHO_PROVIDER_CAPABILITY"],timeout_ms=5000,refresh_interval_ms=0,cwd="/workspace"}}),
        "-c",
        ~s(shell_environment_policy={inherit="none",ignore_default_excludes=false,experimental_use_profile=false,set={#{shell_set}}}),
        "-c",
        ~s(approval_policy="never"),
        "-c",
        default_permissions,
        "-c",
        profile,
        "-c",
        ~s(projects={"/workspace"={trust_level="untrusted"}}),
        "--model",
        "test-model",
        "--skip-git-repo-check",
        "--color",
        "never",
        "--json",
        "-"
      ]
  end

  defp trusted_runtime_context(issue, workspace, configured_repo_url) do
    {:ok, fingerprint} = Workspace.repository_fingerprint(configured_repo_url)

    %RuntimeContext{
      issue_id: issue.id,
      project_id: issue.project_id,
      agent_id: "agent-1",
      adapter: CodexAdapter,
      adapter_config: %{},
      cwd: workspace,
      metadata: %{
        "project_repository_fingerprint" => fingerprint,
        "workspace_source" => "issue_workspace"
      }
    }
  end

  defp managed_checkout!(issue_id) do
    cwd = Workspace.workspace_path(issue_id)
    File.mkdir_p!(cwd)
    on_exit(fn -> File.rm_rf!(cwd) end)
    cwd
  end

  defp init_git_repo!(workspace, origin) do
    File.mkdir_p!(workspace)
    assert {_output, 0} = System.cmd("git", ["init", "--quiet"], cd: workspace)
    assert {_output, 0} = System.cmd("git", ["remote", "add", "origin", origin], cd: workspace)
  end

  defp with_fake_codex(script, fun), do: with_fake_codex(script, false, fn _dir -> fun.() end)

  defp with_fake_codex(script, capture_argv?, fun) do
    dir = Path.join(System.tmp_dir!(), "cympho-codex-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.ln_s!(System.find_executable("python3"), Path.join(dir, "python3"))
    codex_path = Path.join(dir, "codex")
    bwrap_path = Path.join(dir, "bwrap")
    File.write!(codex_path, "#!/bin/sh\n#{script}\n")
    File.chmod!(codex_path, 0o755)

    capture = if capture_argv?, do: ~S(printf '%s\0' "$@" > "${0%/*}/bwrap.argv"), else: ""

    File.write!(
      bwrap_path,
      """
      #!/bin/sh
      #{capture}
      case " $* " in *" --clearenv "*) ;; *) echo "missing clean bwrap environment"; exit 97 ;; esac
      case " $* " in *" --unshare-pid "*) ;; *) echo "missing private pid namespace"; exit 97 ;; esac
      case " $* " in *" --proc /proc "*) ;; *) echo "missing procfs in private pid namespace"; exit 97 ;; esac
      case " $* " in *" --tmpfs /home --dir /home/codex --dir /home/codex/.codex "*) ;; *) echo "missing isolated CODEX_HOME directory"; exit 97 ;; esac
      case " $* " in *" --ro-bind #{System.user_home!()}/.codex "*|*" --bind #{System.user_home!()}/.codex "*|*" --ro-bind #{System.user_home!()}/.config "*|*" --bind #{System.user_home!()}/.config "*|*" --ro-bind #{System.user_home!()}/.ssh "*|*" --bind #{System.user_home!()}/.ssh "*) echo "host configuration was mounted"; exit 97 ;; esac
      case " $* " in *"runtime-test-key"*|*"test-only-provider-key"*) echo "real provider key leaked into bwrap argv"; exit 97 ;; esac
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --setenv) export "$2=$3"; shift 3 ;;
          --ro-bind)
            [ "$3" = "/workspace" ] && export CYMPHO_TEST_WORKSPACE_MOUNT="read-only"
            shift 3
            ;;
          --bind)
            [ "$3" = "/workspace" ] && export CYMPHO_TEST_WORKSPACE_MOUNT="read-write"
            shift 3
            ;;
          --symlink) shift 3 ;;
          --dir|--tmpfs|--cap-drop|--chdir) shift 2 ;;
          --) shift; exec "$@" ;;
          *) shift ;;
        esac
      done
      exit 98
      """
    )

    File.chmod!(bwrap_path, 0o755)
    original_bwrap = Application.get_env(:cympho, :codex_bwrap_path)
    original_api_key = Application.get_env(:cympho, :openai_api_key)
    Application.put_env(:cympho, :codex_bwrap_path, bwrap_path)
    Application.put_env(:cympho, :openai_api_key, "test-only-provider-key")

    try do
      with_path(dir, fn -> fun.(dir) end)
    after
      if original_bwrap do
        Application.put_env(:cympho, :codex_bwrap_path, original_bwrap)
      else
        Application.delete_env(:cympho, :codex_bwrap_path)
      end

      if original_api_key do
        Application.put_env(:cympho, :openai_api_key, original_api_key)
      else
        Application.delete_env(:cympho, :openai_api_key)
      end

      File.rm_rf!(dir)
    end
  end

  defp with_path(path, fun) do
    original = System.get_env("PATH") || ""
    System.put_env("PATH", path)

    try do
      fun.()
    after
      System.put_env("PATH", original)
    end
  end

  defp with_empty_path(fun) do
    dir = Path.join(System.tmp_dir!(), "cympho-empty-path-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    try do
      with_path(dir, fun)
    after
      File.rm_rf!(dir)
    end
  end

  defp process_alive?(os_pid) do
    case System.cmd("/bin/kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true) do
      {_output, 0} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp eventually(fun, attempts \\ 200) do
    cond do
      fun.() -> true
      attempts <= 1 -> false
      true -> Process.sleep(25) && eventually(fun, attempts - 1)
    end
  end

  defp port_output(messages) do
    for {port, {:data, data}} when is_port(port) <- messages, into: "", do: data
  end

  test "prompt_runtime_context/1 projects sandbox workspace before prompt construction" do
    host_context = %RuntimeContext{
      run_id: "run-codex-1",
      issue_id: "issue-1",
      agent_id: "agent-1",
      adapter: :codex,
      adapter_config: %{},
      cwd: "/host/path/to/repo",
      env: %{"CYMPHO_WORKSPACE" => "/host/path/to/repo", "OTHER_VAR" => "kept"}
    }

    projected = CodexAdapter.prompt_runtime_context(host_context)
    assert projected.cwd == "/workspace"
    assert projected.env["CYMPHO_WORKSPACE"] == "/workspace"
    assert projected.env["AGENT_HOME"] == "/workspace"
    assert projected.env["OTHER_VAR"] == "kept"
  end

  test "protected prompt input budget overflow prevents codex execution" do
    with_fake_codex("echo executed\nexit 0", fn ->
      session_id =
        CodexAdapter.run(@issue, "agent-1", self(),
          config: %{
            "timeout" => 5_000,
            "input_budget_bytes" => 100
          }
        )

      assert_receive {:turn_ended_with_error, ^session_id,
                      {:prompt_input_budget_exceeded, details}},
                     5_000

      assert details.budget_bytes == 100
      refute_receive {:session_started, ^session_id}, 100
      refute_receive {:turn_completed, ^session_id, _}, 100
    end)
  end

  test "direct CodexAdapter.run builds prompt with projected /workspace runtime context" do
    issue = %{@issue | id: Ecto.UUID.generate()}
    cwd = managed_checkout!(issue.id)

    host_context = %RuntimeContext{
      run_id: "run-codex-direct-1",
      issue_id: issue.id,
      agent_id: "agent-1",
      adapter: :codex,
      adapter_config: %{},
      cwd: cwd,
      env: %{"CYMPHO_WORKSPACE" => cwd}
    }

    test_pid = self()

    with_fake_codex("echo done\nexit 0", fn ->
      with_mock Cympho.PromptTelemetry, [:passthrough],
        attach_to_run: fn _opts, prompt, _attrs ->
          send(test_pid, {:captured_prompt, prompt})
          :ok
        end do
        session_id =
          CodexAdapter.run(issue, "agent-1", self(),
            config: %{"timeout" => 5_000},
            cwd: cwd,
            runtime_context: host_context
          )

        assert_receive {:captured_prompt, prompt}, 3_000
        assert prompt =~ "Workspace: /workspace"
        refute prompt =~ cwd

        assert_receive {:turn_ended_with_error, ^session_id, _}, 5_000
      end
    end)
  end
end
