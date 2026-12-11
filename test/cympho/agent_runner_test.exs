defmodule Cympho.AgentRunnerTest do
  use ExUnit.Case, async: false

  import Mock

  alias Cympho.Adapters.{Bubblewrap, LocalSandbox}
  alias Cympho.AgentRunner
  alias Cympho.AgentRunner.Mock
  alias Cympho.Secrets.Redaction
  alias Cympho.Workspace

  @receive_timeout 5_000
  @linux? :os.type() == {:unix, :linux}
  @probe_shell if(@linux?, do: "/usr/bin/sh", else: "/bin/sh")

  setup do
    home = new_test_dir!("home")
    set_test_env("HOME", home)
    %{home: home}
  end

  describe "Mock.run/4" do
    test "sends session_started and turn_completed messages" do
      recipient = self()
      issue = %{id: "test-123", title: "Test Issue", description: "Test description"}

      session_id = Mock.run(issue, "agent-1", recipient, mock_delay: 5)

      assert_receive {:session_started, ^session_id}
      assert_receive {:turn_completed, ^session_id, result}
      assert result["type"] == "mock_result"
    end

    test "sends turn_ended_with_error for error mock" do
      recipient = self()
      issue = %{id: "test-456", title: "Error Issue", description: "Test"}

      session_id = Mock.run_with_error(issue, "agent-1", recipient, :test_error)

      assert_receive {:session_started, ^session_id}
      assert_receive {:turn_ended_with_error, ^session_id, :test_error}
    end

    test "sends tool_call_detected messages when include_tool_calls is true" do
      recipient = self()
      issue = %{id: "test-789", title: "Tool Call Issue", description: "Test"}

      session_id = Mock.run(issue, "agent-1", recipient, mock_delay: 5, include_tool_calls: true)

      assert_receive {:session_started, ^session_id}

      # Should receive tool_call_detected for each tool use
      assert_receive {:tool_call_detected, ^session_id, tool_call_1}
      assert tool_call_1["name"] == "bash"
      assert tool_call_1["input"]["command"] == "echo 'test'"

      assert_receive {:tool_call_detected, ^session_id, tool_call_2}
      assert tool_call_2["name"] == "read_file"
      assert tool_call_2["input"]["file_path"] == "/tmp/test.txt"

      # Finally receive turn_completed
      assert_receive {:turn_completed, ^session_id, result}
      assert result["type"] == "mock_result"
    end

    test "does not send tool_call_detected when include_tool_calls is false" do
      recipient = self()
      issue = %{id: "test-999", title: "No Tool Call Issue", description: "Test"}

      session_id = Mock.run(issue, "agent-1", recipient, mock_delay: 5, include_tool_calls: false)

      assert_receive {:session_started, ^session_id}
      assert_receive {:turn_completed, ^session_id, _result}

      # Should not receive any tool_call_detected messages
      refute_receive {:tool_call_detected, _, _}
    end
  end

  describe "ClaudeCodeAdapter.validate_config/1" do
    test "rejects a command that contains metacharacters" do
      assert {:error, "command must be a single executable name without metacharacters"} =
               Cympho.Adapters.ClaudeCodeAdapter.validate_config(%{"command" => "cz; id"})
    end
  end

  describe "run/4" do
    test "adapter config can lower but cannot raise the global output ceiling" do
      assert AgentRunner.effective_max_output_bytes([], %{"max_output_bytes" => 16_384}) ==
               16_384

      assert AgentRunner.effective_max_output_bytes([], %{
               "max_output_bytes" => 80_000_000
             }) == 8_000_000
    end

    test "uses the command from resolved adapter config" do
      tmp_dir = Path.join(System.tmp_dir!(), "cympho-agent-runner-#{System.unique_integer()}")
      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      command = Path.join(tmp_dir, "fake-claude")

      File.write!(
        command,
        "#!#{@probe_shell}\nfor arg in \"$@\"; do [ \"$arg\" = \"--no-input\" ] && exit 9; done\nprintf '%s\\n' '{\"type\":\"result\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}'\n"
      )

      File.chmod!(command, 0o755)

      recipient = self()
      issue = %{id: "config-command", title: "Config command", description: "Use config command"}

      session_id =
        AgentRunner.run(issue, "agent-1", recipient,
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 5_000
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout
      assert_receive {:turn_completed, ^session_id, result}, @receive_timeout
      assert result["type"] == "result"
    end

    test "does not report a parsed result until the CLI process exits" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-exit-order-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      gate = Path.join(tmp_dir, "exit-gate")
      pid_file = Path.join(tmp_dir, "child.pid")
      command = Path.join(tmp_dir, "fake-claude")
      {"", 0} = System.cmd("mkfifo", [gate], stderr_to_stdout: true)

      File.write!(command, """
      #!#{@probe_shell}
      echo $$ > '#{pid_file}'
      printf '%s\n' '{"type":"result","content":[{"type":"text","text":"held until exit"}]}'
      IFS= read -r _ < '#{gate}'
      """)

      File.chmod!(command, 0o755)

      issue = %{
        id: "exit-order-command",
        title: "Exit ordering",
        description: "Hold the process after emitting a result"
      }

      session_id =
        AgentRunner.run(issue, "agent-1", self(),
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 5_000
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout
      assert_receive {:turn_progress, ^session_id, _progress}, @receive_timeout
      os_pid = if @linux?, do: nil, else: pid_file |> File.read!() |> String.trim()
      assert test_cli_alive?(tmp_dir, os_pid)
      refute_received {:turn_completed, ^session_id, _result}
      refute_received {:turn_ended_with_error, ^session_id, _reason}

      File.write!(gate, "exit\n")

      assert_receive {:turn_completed, ^session_id, result}, @receive_timeout
      assert resume_probe_text(result) == "held until exit"
      refute test_cli_alive?(tmp_dir, os_pid)
    end

    test "uses Claude plan permissions without the bypass in Plan and Ask modes" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-read-only-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      command = write_permission_probe!(tmp_dir)

      for mode <- [:planning, :ask] do
        issue = %{
          id: "claude-#{mode}",
          title: "#{mode} permissions",
          description: "Inspect without writing",
          work_mode: mode
        }

        session_id =
          AgentRunner.run(issue, "agent-1", self(),
            cwd: tmp_dir,
            config: %{"command" => command},
            env: %{"ANTHROPIC_API_KEY" => "test-key"},
            stall_timeout: 5_000
          )

        assert_receive {:session_started, ^session_id}, @receive_timeout
        assert_receive {:turn_completed, ^session_id, result}, @receive_timeout
        assert resume_probe_text(result) == "read-only"
      end
    end

    test "keeps the Claude permissions bypass for Standard mode" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-writable-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      command = write_permission_probe!(tmp_dir)

      issue = %{
        id: "claude-standard",
        title: "Standard permissions",
        description: "Retain writable execution",
        work_mode: :standard
      }

      session_id =
        AgentRunner.run(issue, "agent-1", self(),
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 5_000
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout
      assert_receive {:turn_completed, ^session_id, result}, @receive_timeout
      assert resume_probe_text(result) == "writable"
    end

    test "ignores requested resume when cwd is not scoped to the issue workspace" do
      shared_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-shared-#{System.unique_integer()}")

      File.mkdir_p!(shared_dir)
      on_exit(fn -> File.rm_rf!(shared_dir) end)

      command = write_resume_probe!(shared_dir)
      recipient = self()

      issue = %{
        id: "resume-shared",
        title: "Shared cwd resume",
        description: "Resume must not leak stale shared context."
      }

      session_id =
        AgentRunner.run(issue, "agent-1", recipient,
          cwd: shared_dir,
          config: %{"command" => command, "resume" => true},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 5_000
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout
      assert_receive {:turn_completed, ^session_id, result}, @receive_timeout
      assert resume_probe_text(result) == "fresh"
    end

    test "allows requested resume inside the issue-scoped workspace" do
      issue_id = "resume-scoped"
      issue_dir = Cympho.Workspace.workspace_path(issue_id)

      File.mkdir_p!(issue_dir)
      on_exit(fn -> File.rm_rf!(issue_dir) end)

      command = write_resume_probe!(issue_dir)
      recipient = self()

      issue = %{
        id: issue_id,
        title: "Scoped cwd resume",
        description: "Resume is safe when the cwd belongs to this issue."
      }

      session_id =
        AgentRunner.run(issue, "agent-1", recipient,
          config: %{"command" => command, "cwd" => issue_dir, "resume" => true},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 5_000
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout
      assert_receive {:turn_completed, ^session_id, result}, @receive_timeout
      assert resume_probe_text(result) == "resume"
    end

    test "ignores requested resume for comment wakes even inside the issue workspace" do
      issue_id = "resume-comment-wake"
      issue_dir = Cympho.Workspace.workspace_path(issue_id)

      File.mkdir_p!(issue_dir)
      on_exit(fn -> File.rm_rf!(issue_dir) end)

      command = write_resume_probe!(issue_dir)
      recipient = self()

      issue = %{
        id: issue_id,
        title: "Comment wake resume",
        description: "Comment wakes need a fresh prompt turn."
      }

      session_id =
        AgentRunner.run(issue, "agent-1", recipient,
          config: %{"command" => command, "cwd" => issue_dir, "resume" => true},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          wake_context: {"issue_commented", %{"comment_id" => "comment-1"}},
          stall_timeout: 5_000
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout
      assert_receive {:turn_completed, ^session_id, result}, @receive_timeout
      assert resume_probe_text(result) == "fresh"
    end

    test "treats provider quota text on exit zero as an adapter error" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-quota-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      command = Path.join(tmp_dir, "fake-claude")

      File.write!(
        command,
        "#!#{@probe_shell}\nprintf '%s\\n' 'Error: insufficient_quota: You exceeded your current quota'\n"
      )

      File.chmod!(command, 0o755)

      recipient = self()
      issue = %{id: "quota-command", title: "Quota command", description: "Use config command"}

      session_id =
        AgentRunner.run(issue, "agent-1", recipient,
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 5_000
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout

      assert_receive {:turn_ended_with_error, ^session_id,
                      {:provider_failure, :quota_exceeded, snippet}},
                     @receive_timeout

      assert snippet =~ "insufficient_quota"
      refute_receive {:turn_completed, ^session_id, _result}, 100
    end

    test "treats permission-blocked JSON on exit zero as an adapter error" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-blocked-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      command = Path.join(tmp_dir, "fake-claude")

      File.write!(
        command,
        """
        #!#{@probe_shell}
        printf '%s\\n' '{"type":"result","content":[{"type":"text","text":"I am unable to proceed because bash commands require user approval."}]}'
        """
      )

      File.chmod!(command, 0o755)

      recipient = self()

      issue = %{
        id: "permission-blocked-command",
        title: "Permission blocked command",
        description: "Use config command"
      }

      session_id =
        AgentRunner.run(issue, "agent-1", recipient,
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 5_000
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout

      assert_receive {:turn_ended_with_error, ^session_id,
                      {:runtime_failure, :permission_blocked, snippet}},
                     @receive_timeout

      assert snippet =~ "unable to proceed"
      refute_receive {:turn_completed, ^session_id, _result}, 100
    end

    test "a command that hangs with no output at all fails with :stall_timeout" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-hang-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      command = Path.join(tmp_dir, "fake-claude")
      File.write!(command, "#!#{@probe_shell}\nsleep 60\n")
      File.chmod!(command, 0o755)

      recipient = self()
      issue = %{id: "hang-command", title: "Hang command", description: "Never speaks"}

      session_id =
        AgentRunner.run(issue, "agent-1", recipient,
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 300,
          max_run_ms: 60_000
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout
      assert_receive {:turn_ended_with_error, ^session_id, :stall_timeout}, 10_000
      assert eventually(fn -> not Cympho.AdapterSessions.registered?(session_id) end)
    end

    test "an unsandboxed CLI's setup-looking output is a parse error" do
      cwd = new_test_dir!("unsandboxed")

      # The CLI stays alive after the line, so the error must arrive mid-run:
      # a line held back for the exit status would end in a stall instead.
      executable!(cwd, "fake-claude", ~S"""
      printf 'bwrap: synthetic failure\n'
      sleep 30
      """)

      with_mock LocalSandbox, [:passthrough], required?: fn -> false end do
        session = sandbox_run(cwd, stall_timeout: 20_000)

        assert_receive {:turn_ended_with_error, ^session,
                        {:parse_error, "bwrap: synthetic failure\n"}},
                       @receive_timeout

        assert_sandbox_stopped(session)
      end
    end

    test "a mid-run parse error kills the CLI instead of abandoning it" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-parse-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      pid_file = Path.join(tmp_dir, "child.pid")
      gate = Path.join(tmp_dir, "emit-error")

      # A login shell's profile scripts (or ~/.cld, which CLAUDE.md tells
      # developers to use) print to stdout before the CLI does. That preamble
      # arrives as its own first chunk: not empty, not "Thinking", not JSON,
      # not provider-failure text — so it parses as {:parse_error, _} while the
      # child is still working. If that branch returns without closing the
      # port, the CLI keeps running in the issue workspace, still billing, with
      # nothing left tracking it.
      # On Linux the gate lets the test confirm the CLI is alive before the preamble.
      command = Path.join(tmp_dir, "fake-claude")
      preamble = "printf 'shell preamble from profile\\n'"
      write_pid = "echo $$ > '#{pid_file}'"

      lines =
        if @linux? do
          [write_pid, "while [ ! -e '#{gate}' ]; do sleep 0.01; done", preamble]
        else
          [preamble, write_pid]
        end

      File.write!(command, Enum.join(["#!#{@probe_shell}" | lines] ++ ["sleep 10\n"], "\n"))

      File.chmod!(command, 0o755)

      recipient = self()

      issue = %{
        id: "parse-error-command",
        title: "Parse error command",
        description: "Emits a preamble"
      }

      session_id =
        AgentRunner.run(issue, "agent-1", recipient,
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 30_000,
          max_run_ms: 60_000
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout

      if @linux? do
        assert eventually(fn -> File.exists?(pid_file) and test_cli_alive?(tmp_dir, nil) end, 120)
        File.touch!(gate)
      end

      assert_receive {:turn_ended_with_error, ^session_id, {:parse_error, _output}},
                     @receive_timeout

      assert eventually(fn -> File.exists?(pid_file) end)
      os_pid = pid_file |> File.read!() |> String.trim()
      assert os_pid != ""

      refute test_cli_alive?(tmp_dir, os_pid),
             "the CLI subprocess was still alive when the terminal error arrived"

      assert eventually(fn -> not Cympho.AdapterSessions.registered?(session_id) end)
    end

    test "a worker that crashes before starting still reports the failure" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-crash-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      command = Path.join(tmp_dir, "fake-claude")
      File.write!(command, "#!#{@probe_shell}\nprintf 'never runs'\n")
      File.chmod!(command, 0o755)

      recipient = self()
      issue = %{id: "crash-command", title: "Crash command", description: "Dies during setup"}

      # Every other adapter wraps its worker so a crash is reported; this one
      # did not. Because the failure happens before any message is sent, the
      # orchestrator kept stamping run heartbeats — which hides the run from the
      # watchdog's stale scan — and its own dead-worker detector only arms once
      # it has seen the session registered on a tick 30s later. The issue sat
      # :in_progress behind a live orchestrator indefinitely.
      session_id =
        AgentRunner.run(issue, "agent-1", recipient,
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"CYMPHO_BAD_ENV" => %{definitely: "not a string"}},
          stall_timeout: 5_000
        )

      assert_receive {:turn_ended_with_error, ^session_id, reason}, @receive_timeout
      assert match?({:adapter_crash, _}, reason) or match?({:adapter_exit, _, _}, reason)

      refute_received {:session_started, ^session_id}
      assert eventually(fn -> not Cympho.AdapterSessions.registered?(session_id) end)
    end

    test "max_run_ms kills a dripping process independent of stall resets" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-drip-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      # Drip non-JSON output forever so stall_timeout keeps resetting, but the
      # absolute max_run_ms wall clock must still kill the session.
      command = Path.join(tmp_dir, "fake-claude")

      File.write!(
        command,
        """
        #!#{@probe_shell}
        while true; do
          printf 'Thinking...\\n'
          sleep 0.05
        done
        """
      )

      File.chmod!(command, 0o755)

      recipient = self()
      issue = %{id: "drip-command", title: "Drip command", description: "Never finishes"}

      session_id =
        AgentRunner.run(issue, "agent-1", recipient,
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          # Stall is long enough that drip would keep resetting it forever.
          stall_timeout: 5_000,
          max_run_ms: 400
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout
      assert_receive {:turn_ended_with_error, ^session_id, :max_run_timeout}, 10_000
      refute_receive {:turn_completed, ^session_id, _result}, 100
      assert eventually(fn -> not Cympho.AdapterSessions.registered?(session_id) end)
    end

    test "kills a process that exceeds the stdout cap and reports only a bounded tail" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-output-cap-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      pid_file = Path.join(tmp_dir, "child.pid")
      command = Path.join(tmp_dir, "fake-claude")
      gate = Path.join(tmp_dir, "emit-output")
      wait = if @linux?, do: "while [ ! -e '#{gate}' ]; do sleep 0.01; done", else: ""

      File.write!(command, """
      #!#{@probe_shell}
      echo $$ > '#{pid_file}'
      #{wait}
      printf '{\"result\":\"'
      while true; do
        printf 'tail-marker-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n'
      done
      """)

      File.chmod!(command, 0o755)

      issue = %{
        id: "output-cap-command",
        title: "Output cap command",
        description: "Never completes its JSON output"
      }

      session_id =
        AgentRunner.run(issue, "agent-1", self(),
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 5_000,
          max_run_ms: 5_000,
          max_output_bytes: 16_384
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout

      if @linux? do
        assert eventually(fn -> File.exists?(pid_file) and test_cli_alive?(tmp_dir, nil) end, 120)
        File.touch!(gate)
      end

      assert_receive {:turn_ended_with_error, ^session_id,
                      {:output_limit_exceeded, 16_384, tail}},
                     @receive_timeout

      assert byte_size(tail) <= 8_192
      assert tail =~ "tail-marker"
      refute tail =~ ~s({"result":")
      assert eventually(fn -> File.exists?(pid_file) end)

      os_pid = pid_file |> File.read!() |> String.trim()

      if @linux? do
        refute test_cli_alive?(tmp_dir, nil)
      else
        assert eventually(fn -> not os_process_alive?(os_pid) end, 60)
      end

      assert eventually(fn -> not Cympho.AdapterSessions.registered?(session_id) end)
    end

    test "an output limit tail does not start partway through a secret" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-tail-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      command = Path.join(tmp_dir, "fake-claude")
      secret = "plain-deploy-sentinel-" <> String.duplicate("Q", 178)
      line = ~s({"result":") <> String.duplicate("x", 689) <> secret

      File.write!(command, """
      #!#{@probe_shell}
      printf '%s\\n' '#{line}'
      while true; do
        printf 'yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\\n'
      done
      """)

      File.chmod!(command, 0o755)
      issue = %{id: "tail-boundary", title: "Tail boundary", description: "Floods output"}

      session_id =
        AgentRunner.run(issue, "agent-1", self(),
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 5_000,
          max_run_ms: 5_000,
          max_output_bytes: 9_000
        )

      assert_receive {:turn_ended_with_error, ^session_id, {:output_limit_exceeded, 9_000, tail}},
                     @receive_timeout

      refute tail =~ "QQQQ"
      assert String.starts_with?(tail, "yyy")
    end

    test "redacts a run secret that spans the provider failure snippet cut" do
      issue = %{id: Ecto.UUID.generate(), title: "Snippet boundary", description: "Rate limited"}
      tmp_dir = managed_checkout!(issue.id)

      command = Path.join(tmp_dir, "fake-claude")
      secret = "plain-deploy-sentinel-" <> String.duplicate("Q", 20)
      output = "rate limit exceeded " <> String.duplicate("x", 470) <> " " <> secret <> " done"
      File.write!(command, "#!#{@probe_shell}\nprintf '%s' '#{output}'\nexit 0\n")
      File.chmod!(command, 0o755)

      context = %Cympho.RuntimeContext{
        issue_id: issue.id,
        agent_id: "agent-1",
        adapter: :claude_code,
        adapter_config: %{},
        cwd: tmp_dir,
        env: %{"DEPLOY_VALUE" => secret},
        secret_keys: ["DEPLOY_VALUE"]
      }

      session_id =
        AgentRunner.run(issue, "agent-1", self(),
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          runtime_context: context,
          stall_timeout: 5_000
        )

      assert_receive {:turn_ended_with_error, ^session_id,
                      {:provider_failure, :rate_limited, snippet}},
                     @receive_timeout

      refute snippet =~ "plain-dep"
      assert snippet =~ "[REDACTE"
    end

    test "an output limit tail does not end partway through a secret" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-tail-end-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      command = Path.join(tmp_dir, "fake-claude")
      secret = "plain-deploy-sentinel-" <> String.duplicate("Q", 60)
      head = ~s({"result":") <> String.duplicate("x", 500)
      # 512 + 470 bytes leave room for only part of the secret before the
      # relay's limit + 1 cut at byte 1_001.
      line = String.duplicate("y", 470) <> secret

      File.write!(
        command,
        "#!#{@probe_shell}\nprintf '%s\\n%s\\n' '#{head}' '#{line}'\nsleep 5\n"
      )

      File.chmod!(command, 0o755)
      issue = %{id: "tail-end", title: "Tail end", description: "Floods output"}

      session_id =
        AgentRunner.run(issue, "agent-1", self(),
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 5_000,
          max_run_ms: 5_000,
          max_output_bytes: 1_000
        )

      assert_receive {:turn_ended_with_error, ^session_id, {:output_limit_exceeded, 1_000, tail}},
                     @receive_timeout

      assert tail == head <> "\n"
    end

    test "provider failure text waits for a secret split across output chunks" do
      issue = %{id: Ecto.UUID.generate(), title: "Split provider", description: "Rate limited"}
      {command, context, secret, gate} = split_secret_command(issue, "rate limit exceeded")

      session_id =
        AgentRunner.run(issue, "agent-1", self(),
          cwd: context.cwd,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          runtime_context: context,
          stall_timeout: 5_000
        )

      release_after_first_progress(session_id, gate)

      assert_receive {:turn_ended_with_error, ^session_id,
                      {:provider_failure, :rate_limited, snippet}},
                     @receive_timeout

      assert snippet =~ "[REDACTED]"
      refute snippet =~ String.slice(secret, 0, 10)
    end

    test "parse errors wait for a secret split across output chunks" do
      issue = %{id: Ecto.UUID.generate(), title: "Split parse", description: "Preamble"}
      {command, context, secret, gate} = split_secret_command(issue, "shell preamble")

      session_id =
        AgentRunner.run(issue, "agent-1", self(),
          cwd: context.cwd,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          runtime_context: context,
          stall_timeout: 5_000
        )

      release_after_first_progress(session_id, gate)

      assert_receive {:turn_ended_with_error, ^session_id, {:parse_error, _output} = reason},
                     @receive_timeout

      # The orchestrator redacts with the run's secrets; that only works on
      # the whole value, so the reported output must hold it in full.
      redacted =
        inspect(Redaction.redact_term(reason, Redaction.runtime_secrets(context)))

      assert redacted =~ "shell preamble [REDACTED]"
      refute redacted =~ String.slice(secret, 0, 10)
    end

    test "an unfinished Thinking line is held, so a secret it splits is never cut" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-thinking-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      # The gate holds the rest back until the line's first write has been
      # reported as its own chunk, ending partway through a secret; the
      # result follows the line.
      command = Path.join(tmp_dir, "fake-claude")
      gate = Path.join(tmp_dir, "go")

      File.write!(command, """
      #!#{@probe_shell}
      printf '%s' 'Thinking about plain-chunk-'
      while [ ! -e '#{gate}' ]; do sleep 0.01; done
      printf '%s\\n%s\\n' 'sentinel-value-0123 done' '{"type":"result","result":"Done."}'
      exit 0
      """)

      File.chmod!(command, 0o755)
      issue = %{id: "split-thinking", title: "Split thinking", description: "Thinking"}

      session_id =
        AgentRunner.run(issue, "agent-1", self(),
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 5_000
        )

      release_after_first_progress(session_id, gate)

      assert_receive {:turn_completed, ^session_id, %{"result" => "Done."}}, @receive_timeout
      refute_received {:turn_ended_with_error, ^session_id, _reason}
    end

    test "a clean exit with no output fails with :no_output instead of ending silently" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-silent-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      command = Path.join(tmp_dir, "fake-claude")
      File.write!(command, "#!#{@probe_shell}\nexit 0\n")
      File.chmod!(command, 0o755)

      recipient = self()
      issue = %{id: "silent-command", title: "Silent command", description: "Says nothing"}

      session_id =
        AgentRunner.run(issue, "agent-1", recipient,
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 5_000
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout
      assert_receive {:turn_ended_with_error, ^session_id, :no_output}, @receive_timeout
      refute_receive {:turn_completed, ^session_id, _result}, 100
    end

    test "a JSON result split across output chunks is reassembled" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-chunked-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      command = Path.join(tmp_dir, "fake-claude")

      # Emit the JSON head, flush, pause so the port delivers two chunks,
      # then emit the tail.
      File.write!(
        command,
        """
        #!#{@probe_shell}
        printf '%s' '{"type":"result","content":[{"type":"text","te'
        sleep 1
        printf '%s\\n' 'xt":"chunked"}]}'
        """
      )

      File.chmod!(command, 0o755)

      recipient = self()
      issue = %{id: "chunked-command", title: "Chunked command", description: "Splits output"}

      session_id =
        AgentRunner.run(issue, "agent-1", recipient,
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 5_000
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout
      assert_receive {:turn_completed, ^session_id, result}, @receive_timeout
      assert resume_probe_text(result) == "chunked"
    end
  end

  describe "run/4 failures after a billed result" do
    test "a stall after the result still reports its usage and cost" do
      # Long enough that the result always lands before the stall deadline.
      session_id =
        run_billed_claude!(~s({"type":"result","result":"Done."}), stall_timeout: 3_000)

      assert_receive {:turn_ended_with_error, ^session_id, :stall_timeout, billed}, 15_000
      assert billed["total_cost_usd"] == 0.12
      assert billed["usage"] == %{"input_tokens" => 1000, "output_tokens" => 200}
    end

    test "cancelling after the result still reports its usage and cost" do
      session_id = run_billed_claude!(~s({"type":"result","result":"Done."}))

      assert_receive {:turn_progress, ^session_id, _progress}, @receive_timeout
      assert :ok = Cympho.AdapterSessions.cancel_and_wait(session_id, :operator_stop, 5_000)

      assert_receive {:turn_ended_with_error, ^session_id, {:cancelled, :operator_stop}, billed},
                     @receive_timeout

      assert billed["total_cost_usd"] == 0.12
    end

    test "a cancel queued ahead of the result's output still reports its usage and cost" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "cympho-agent-runner-queued-#{System.unique_integer()}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      gate = Path.join(tmp_dir, "go")
      started = Path.join(tmp_dir, "started")

      billed =
        Jason.encode!(%{
          "type" => "result",
          "result" => "Done.",
          "usage" => %{"input_tokens" => 1000, "output_tokens" => 200},
          "total_cost_usd" => 0.12
        })

      command = Path.join(tmp_dir, "fake-claude")

      File.write!(command, """
      #!#{@probe_shell}
      : > '#{started}'
      while [ ! -e '#{gate}' ]; do sleep 0.01; done
      printf '%s\\n' '#{billed}'
      exec sleep 30
      """)

      File.chmod!(command, 0o755)

      session_id =
        AgentRunner.run(
          %{id: "queued-result", title: "Queued", description: "Queued"},
          "agent-1",
          self(),
          cwd: tmp_dir,
          config: %{"command" => command},
          env: %{"ANTHROPIC_API_KEY" => "test-key"},
          stall_timeout: 30_000,
          max_run_ms: 60_000
        )

      assert_receive {:session_started, ^session_id}, @receive_timeout
      assert eventually(fn -> File.exists?(started) end, 400)
      assert {:ok, worker} = Cympho.AdapterSessions.owner(session_id)

      # Hold the worker so the cancel is queued ahead of the result's output.
      true = :erlang.suspend_process(worker)
      assert :ok = Cympho.AdapterSessions.cancel(session_id, :operator_stop)
      File.touch!(gate)

      assert eventually(
               fn ->
                 {:messages, messages} = Process.info(worker, :messages)

                 Enum.any?(messages, fn
                   {port, {:data, data}} when is_port(port) -> data =~ "total_cost_usd"
                   _message -> false
                 end)
               end,
               400
             )

      true = :erlang.resume_process(worker)

      assert_receive {:turn_ended_with_error, ^session_id, {:cancelled, :operator_stop}, result},
                     @receive_timeout

      assert result["total_cost_usd"] == 0.12
      refute_received {:turn_completed, ^session_id, _result}
    end

    test "a rejected result still reports its usage and cost" do
      session_id =
        run_billed_claude!(
          ~s({"type":"result","result":"I am unable to proceed because bash commands require user approval."}),
          exit: true
        )

      assert_receive {:turn_ended_with_error, ^session_id,
                      {:runtime_failure, :permission_blocked, _snippet}, billed},
                     @receive_timeout

      assert billed["total_cost_usd"] == 0.12
    end
  end

  describe "run/4 results marked as errors" do
    test "a result marked is_error with rate limit text is a provider failure, not a reply" do
      session_id =
        run_result_claude!(~s({"type":"result","is_error":true,"result":"rate limit exceeded"}))

      assert_receive {:turn_ended_with_error, ^session_id,
                      {:provider_failure, :rate_limited, snippet}},
                     @receive_timeout

      assert snippet =~ "rate limit exceeded"
      assert :ok = Cympho.AdapterSessions.wait_for_exit(session_id, @receive_timeout)
      refute_received {:turn_completed, ^session_id, _result}
    end

    test "an error_max_turns result is a failed run that still reports its usage" do
      json =
        Jason.encode!(%{
          "type" => "result",
          "subtype" => "error_max_turns",
          "content" => [
            %{"type" => "tool_use", "id" => "call-1", "name" => "Read", "input" => %{}}
          ]
        })

      session_id = run_billed_claude!(json, exit: true)

      assert_receive event when elem(event, 1) == session_id and elem(event, 0) != :turn_progress,
                     @receive_timeout

      assert {:tool_call_detected, ^session_id, %{"id" => "call-1", "name" => "Read"}} = event

      assert_receive {:turn_ended_with_error, ^session_id, {:result_error, "error_max_turns"},
                      billed},
                     @receive_timeout

      assert billed["total_cost_usd"] == 0.12
      assert billed["usage"] == %{"input_tokens" => 1000, "output_tokens" => 200}
      assert :ok = Cympho.AdapterSessions.wait_for_exit(session_id, @receive_timeout)
      refute_received {:turn_completed, ^session_id, _result}
    end

    test "an error_* subtype without is_error is a failed run" do
      session_id = run_result_claude!(~s({"type":"result","subtype":"error_during_execution"}))

      assert_receive {:turn_ended_with_error, ^session_id,
                      {:result_error, "error_during_execution"}},
                     @receive_timeout

      assert :ok = Cympho.AdapterSessions.wait_for_exit(session_id, @receive_timeout)
      refute_received {:turn_completed, ^session_id, _result}
    end

    test "a flag alone fails the run without a subtype" do
      session_id = run_result_claude!(~s({"type":"result","is_error":true}))

      assert_receive {:turn_ended_with_error, ^session_id, {:result_error, nil}}, @receive_timeout
      assert :ok = Cympho.AdapterSessions.wait_for_exit(session_id, @receive_timeout)
      refute_received {:turn_completed, ^session_id, _result}
    end

    test "a flagged result keeps its subtype and fails the run on a nonzero exit" do
      json = ~s({"type":"result","subtype":"success","is_error":true})
      session_id = run_billed_claude!(json, exit: 1)

      assert_receive {:turn_ended_with_error, ^session_id, {:result_error, "success"}, billed},
                     @receive_timeout

      assert billed["total_cost_usd"] == 0.12
      assert :ok = Cympho.AdapterSessions.wait_for_exit(session_id, @receive_timeout)
      refute_received {:turn_completed, ^session_id, _result}
    end

    test "a non-text subtype on a marked result is reported as nil" do
      for subtype <- [7, ["insufficient_quota"]] do
        json = Jason.encode!(%{"type" => "result", "is_error" => true, "subtype" => subtype})
        session_id = run_result_claude!(json)

        assert_receive {:turn_ended_with_error, ^session_id, {:result_error, nil}},
                       @receive_timeout

        assert :ok = Cympho.AdapterSessions.wait_for_exit(session_id, @receive_timeout)
        refute_received {:turn_completed, ^session_id, _result}
      end
    end

    test "a marked result does not stop a CLI held open after reporting it" do
      json =
        Jason.encode!(%{
          "type" => "result",
          "subtype" => "error_max_turns",
          "content" => [
            %{"type" => "tool_use", "id" => "held-open", "name" => "Read", "input" => %{}}
          ]
        })

      session_id = run_billed_claude!(json)
      assert_receive {:tool_call_detected, ^session_id, %{"id" => "held-open"}}, 15_000
      assert :ok = Cympho.AdapterSessions.cancel_and_wait(session_id, :operator_stop)

      assert_receive {:turn_ended_with_error, ^session_id, {:cancelled, :operator_stop},
                      %{"subtype" => "error_max_turns", "total_cost_usd" => 0.12}},
                     @receive_timeout

      refute_received {:turn_completed, ^session_id, _result}
      refute_received {:turn_ended_with_error, ^session_id, _reason}
      refute_received {:turn_ended_with_error, ^session_id, _reason, _billed}
    end

    test "a successful result is still the agent's reply" do
      reply = "Added handling for rate limit exceeded responses."

      json =
        Jason.encode!(%{
          "type" => "result",
          "subtype" => "success",
          "is_error" => false,
          "result" => reply
        })

      session_id = run_result_claude!(json)
      assert_receive {:turn_completed, ^session_id, result}, @receive_timeout
      assert result["result"] == reply
    end

    test "an error subtype without is_error preserves a rate limit from the errors list" do
      result = %{
        "type" => "result",
        "subtype" => "error_during_execution",
        "errors" => ["Couldn't continue: rate limit exceeded"]
      }

      session_id = run_result_claude!(Jason.encode!(result))

      assert_receive {:turn_ended_with_error, ^session_id,
                      {:provider_failure, :rate_limited, snippet}},
                     @receive_timeout

      assert snippet =~ "Couldn't continue: rate limit exceeded"
      assert :ok = Cympho.AdapterSessions.wait_for_exit(session_id, @receive_timeout)
      refute_received {:turn_completed, ^session_id, _result}
    end

    test "a provider failure retains the original result with usage but no cost" do
      result = %{
        "type" => "result",
        "is_error" => true,
        "result" => "rate limit exceeded",
        "usage" => %{"input_tokens" => 17, "output_tokens" => 3}
      }

      session_id = run_result_claude!(Jason.encode!(result))

      assert_receive {:turn_ended_with_error, ^session_id,
                      {:provider_failure, :rate_limited, _snippet}, ^result},
                     @receive_timeout

      assert :ok = Cympho.AdapterSessions.wait_for_exit(session_id, @receive_timeout)
      refute_received {:turn_completed, ^session_id, _result}
    end
  end

  test "only prepares the managed checkout for a sandboxed run with a runtime context" do
    issue = %{id: Ecto.UUID.generate()}
    cwd = managed_checkout!(issue.id)
    other_id = Ecto.UUID.generate()
    other_cwd = managed_checkout!(other_id)
    child = Path.join(cwd, "child")
    File.mkdir!(child)

    context = %Cympho.RuntimeContext{
      issue_id: issue.id,
      agent_id: "agent-1",
      adapter: :claude_code,
      adapter_config: %{},
      cwd: cwd
    }

    owner = self()

    with_mock LocalSandbox, [:passthrough],
      required?: fn -> true end,
      prepare: fn request ->
        send(owner, {:sandbox_request, request.workspace})
        {:error, :local_isolation_unavailable}
      end do
      session = sandbox_run(cwd, issue: issue, runtime_context: context)
      assert_receive {:sandbox_request, ^cwd}, @receive_timeout
      assert_sandbox_refusal(session, :local_isolation_unavailable)

      for {selected, supplied} <- [
            {other_cwd, %{context | issue_id: other_id, cwd: other_cwd}},
            {child, context},
            {child, %{context | cwd: child}},
            {Workspace.workspace_root(), %{context | cwd: Workspace.workspace_root()}},
            {other_cwd, %{context | cwd: other_cwd}},
            {cwd, %{context | cwd: child}},
            {cwd, %{cwd: cwd}},
            {cwd, Map.from_struct(context)},
            {cwd, Map.delete(context, :cwd)}
          ] do
        session = sandbox_run(selected, issue: issue, runtime_context: supplied)
        assert_sandbox_refusal(session, :local_workspace_unavailable)
        refute_received {:sandbox_request, _}
      end

      File.rmdir!(child)
      File.rmdir!(cwd)
      session = sandbox_run(cwd, issue: issue, runtime_context: context)
      assert_sandbox_refusal(session, :local_workspace_unavailable)
      refute_received {:sandbox_request, _}
    end
  end

  test "ignores config cwd only for sandboxed launches" do
    issue = %{id: Ecto.UUID.generate()}
    cwd = managed_checkout!(issue.id)
    configured = new_test_dir!("configured-cwd")

    command =
      executable!(configured, "fake-claude", ~S(printf '%s\n' '{"result":"ok"}'; touch ran))

    opts = [budgeted_prompt: "probe", config: %{"command" => command, "cwd" => configured}]
    owner = self()

    with_mock LocalSandbox, [:passthrough],
      required?: fn -> true end,
      prepare: fn request ->
        send(owner, {:sandbox_request, request.workspace})
        {:error, :local_isolation_unavailable}
      end do
      session = AgentRunner.run(issue, "agent-1", self(), opts)
      assert_receive {:sandbox_request, ^cwd}, @receive_timeout
      assert_sandbox_refusal(session, :local_isolation_unavailable)
    end

    with_mock LocalSandbox, [:passthrough], required?: fn -> false end do
      session = AgentRunner.run(issue, "agent-1", self(), opts)
      assert_receive {:turn_completed, ^session, %{"result" => "ok"}}, @receive_timeout
      assert File.exists?(Path.join(configured, "ran"))
      refute File.exists?(Path.join(cwd, "ran"))
    end
  end

  describe "sandboxed run/4" do
    setup %{home: home} do
      dir = new_test_dir!("sandbox")
      cwd = Path.join(dir, "checkout")
      File.mkdir!(cwd)
      set_test_config(:local_sandbox_tool_roots, [])

      fake =
        executable!(
          dir,
          "fake-bwrap",
          ~S"""
          directory=${0%/*}
          printf '%s\0' "$@" > "$directory/argv"
          cat <&3 > "$directory/fd3"
          cat <&4 > "$directory/fd4"
          for options in "$directory/fd3" "$directory/fd4"; do
            while IFS= read -r -d '' flag && IFS= read -r -d '' name && IFS= read -r -d '' value; do
              [ "$flag" = --setenv ] || exit 97
              export "$name=$value"
            done < "$options"
          done
          while [ "$#" -gt 0 ]; do
            case "$1" in
              --chdir) cd "$2" || exit 98; shift ;;
              --) shift; exec "$@" ;;
            esac
            shift
          done
          exit 99
          """,
          "/bin/bash"
        )

      set_test_config(:codex_bwrap_path, fake)
      %{dir: dir, cwd: cwd, home: home, fake_bwrap: fake}
    end

    test "passes prompt, run and provider variables, mounts and Claude flags", ctx do
      command =
        executable!(ctx.cwd, "fake-claude", ~S"""
        cat > captured-prompt
        printf '{"result":"%s"}\n' "$ANTHROPIC_API_KEY"
        """)

      File.write!(Path.join(ctx.home, ".cld"), ~S"""
      printf 'synthetic provider stdout\n'
      printf 'synthetic provider stderr\n' >&2
      ANTHROPIC_API_KEY='synthetic-provider-value'
      """)

      prompt = "line one\nline two"
      run_api_key = "synthetic-run-key"
      run_value = "synthetic run value 'with spaces'"

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        for {mode, mount, permissions} <- [
              {:standard, "--bind", ["--dangerously-skip-permissions"]},
              {:planning, "--ro-bind", ["--permission-mode", "plan"]},
              {:ask, "--ro-bind", ["--permission-mode", "plan"]}
            ] do
          session =
            sandbox_run(ctx.cwd,
              issue: %{id: "sandbox-modes", work_mode: mode},
              budgeted_prompt: prompt,
              env: %{"ANTHROPIC_API_KEY" => run_api_key, :RUN_TEST => run_value}
            )

          assert_receive {:session_started, ^session}, @receive_timeout

          assert_receive {:turn_completed, ^session, %{"result" => "synthetic-provider-value"}},
                         @receive_timeout

          assert_sandbox_stopped(session)
          assert File.read!(Path.join(ctx.cwd, "captured-prompt")) == prompt <> "\n"
          args = recorded_args(ctx)
          assert [mount, ctx.cwd, ctx.cwd] in triples(args)

          assert Enum.drop_while(args, &(&1 != "--")) ==
                   ["--", command, "-p", "--bare"] ++ permissions ++ ["--output-format", "json"]

          run = recorded_tokens(ctx, "fd3")
          assert ["--setenv", "RUN_TEST", run_value] in triples(run)
          assert ["--setenv", "ANTHROPIC_API_KEY", run_api_key] in triples(run)

          assert recorded_tokens(ctx, "fd4") ==
                   ["--setenv", "ANTHROPIC_API_KEY", "synthetic-provider-value"]

          refute Enum.any?(args, &String.contains?(&1, [run_value, run_api_key, prompt]))
          refute File.exists?(sandbox_run_dir(ctx))
        end
      end
    end

    test "omits empty run variables and an unconfigured API key from the sandbox options", ctx do
      executable!(ctx.cwd, "fake-claude", ~S(printf '%s\n' '{"result":"ok"}'))
      set_test_config(:anthropic_api_key, nil)

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        session = sandbox_run(ctx.cwd, env: %{"RUN_EMPTY" => ""})
        assert_receive {:turn_completed, ^session, %{"result" => "ok"}}, @receive_timeout
        assert_sandbox_stopped(session)

        run = recorded_tokens(ctx, "fd3")
        refute "ANTHROPIC_API_KEY" in run
        refute "RUN_EMPTY" in run
      end
    end

    test "binds a bare command found on the operator PATH but does not do so for adapter config",
         ctx do
      name = "cympho-synthetic-claude"
      command = executable!(ctx.dir, name, ~S(printf '%s\n' '{"result":"operator"}'))
      set_test_config(:claude_code_command, name)
      set_test_env("PATH", ctx.dir <> ":" <> System.get_env("PATH", "/usr/bin:/bin"))
      test_pid = self()

      with_mock LocalSandbox, [:passthrough],
        required?: fn -> true end,
        prepare: fn request ->
          send(test_pid, {:sandbox_request, request})
          :meck.passthrough([request])
        end do
        session = sandbox_run(ctx.cwd, config: %{})

        assert_receive {:sandbox_request, %{command: ^command, operator_command?: true}},
                       @receive_timeout

        assert_receive {:turn_completed, ^session, %{"result" => "operator"}}, @receive_timeout
        assert_sandbox_stopped(session)
        assert ["--ro-bind", command, command] in triples(recorded_args(ctx))

        File.rm!(Path.join(ctx.dir, "argv"))
        session = sandbox_run(ctx.cwd, config: %{"command" => name})

        assert_receive {:sandbox_request, %{command: ^name, operator_command?: false}},
                       @receive_timeout

        assert_sandbox_refusal(session, :local_command_unavailable)
        refute File.exists?(Path.join(ctx.dir, "argv"))
      end
    end

    test "only a matching UUID runtime context uses a persistent, issue-specific home", ctx do
      company_id = Ecto.UUID.generate()
      agent_id = Ecto.UUID.generate()
      issue_id = Ecto.UUID.generate()
      other_issue = Ecto.UUID.generate()
      cwd = managed_checkout!(issue_id)
      other_cwd = managed_checkout!(other_issue)

      for dir <- [cwd, other_cwd] do
        executable!(dir, "fake-claude", ~S(printf '%s\n' '{"result":"ok"}'))
      end

      context = %Cympho.RuntimeContext{
        company_id: company_id,
        issue_id: issue_id,
        agent_id: agent_id,
        adapter: :claude_code,
        adapter_config: %{},
        cwd: cwd
      }

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        paths =
          for {id, run_context} <- [
                {issue_id, context},
                {issue_id, context},
                {other_issue, %{context | issue_id: other_issue, cwd: other_cwd}},
                {issue_id, nil},
                {issue_id, %{context | agent_id: Ecto.UUID.generate()}},
                {issue_id, %{context | company_id: String.duplicate("x", 16)}}
              ] do
            session =
              sandbox_run(Workspace.workspace_path(id),
                issue: %{id: id},
                agent_id: agent_id,
                runtime_context: run_context
              )

            assert_receive {:turn_completed, ^session, %{"result" => "ok"}}, @receive_timeout
            assert_sandbox_stopped(session)
            path = sandbox_home(ctx)
            {path, File.dir?(path)}
          end

        assert [{first, true}, {second, true}, {other, true} | disposable] = paths
        assert first == second
        assert Path.basename(first) == issue_id
        assert Path.basename(other) == other_issue
        assert first != other
        on_exit(fn -> File.rm_rf!(Path.dirname(Path.dirname(first))) end)

        assert Enum.all?(disposable, fn {path, present?} ->
                 not present? and String.starts_with?(Path.basename(Path.dirname(path)), "run-")
               end)

        session =
          sandbox_run(cwd,
            issue: %{id: other_issue},
            agent_id: agent_id,
            runtime_context: context
          )

        assert_sandbox_refusal(session, :local_workspace_unavailable)
      end
    end

    test "refuses missing bubblewrap without starting or leaving a run directory", ctx do
      executable!(ctx.cwd, "fake-claude", "touch ran")
      set_test_config(:codex_bwrap_path, Path.join(ctx.dir, "missing-bwrap"))
      before = sandbox_run_dirs()

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        with_mock Bubblewrap, [:passthrough], binary: fn -> nil end do
          session = sandbox_run(ctx.cwd)
          assert_sandbox_refusal(session, :local_isolation_unavailable)
        end
      end

      assert sandbox_run_dirs() == before
      refute File.exists?(Path.join(ctx.cwd, "ran"))
    end

    test "refuses a linked checkout before starting", ctx do
      link = Path.join(ctx.dir, "linked-checkout")
      File.ln_s!(ctx.cwd, link)

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        assert_sandbox_refusal(sandbox_run(link), :local_workspace_unavailable)
      end

      refute File.exists?(Path.join(ctx.dir, "argv"))
    end

    test "classifies setup errors only at nonzero exit, even when prefix or exit is delayed",
         ctx do
      executable!(ctx.cwd, "fake-claude", "exit 97")
      gate = Path.join(ctx.dir, "exit-gate")
      wait = "while [ ! -e '#{gate}' ]; do sleep 0.01; done\n"
      line = "printf 'bwrap: synthetic failure\\n'\n"

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        for {body, gated?} <- [
              {line, false},
              {"printf bwra\n" <> wait <> "printf 'p: synthetic failure\\n'\n", true},
              {line <> wait, true}
            ] do
          File.rm(gate)
          File.write!(ctx.fake_bwrap, "#!/bin/sh\n" <> body <> "exit 1\n")
          before = sandbox_run_dirs()
          session = sandbox_run(ctx.cwd)
          assert_receive {:session_started, ^session}, @receive_timeout

          if gated? do
            assert_receive {:turn_progress, ^session, _}, @receive_timeout
            refute_receive {:turn_ended_with_error, ^session, _}, 100
            File.touch!(gate)
          end

          assert_receive {:turn_ended_with_error, ^session, :local_isolation_unavailable},
                         @receive_timeout

          assert_sandbox_stopped(session)
          assert sandbox_run_dirs() == before
        end
      end
    end

    test "keeps ordinary parse and provider errors, including a setup-looking line on exit zero",
         ctx do
      executable!(ctx.cwd, "fake-claude", "exit 97")

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        for {line, exit_code, expected} <- [
              {"bwrap: synthetic failure", 0, {:parse_error, "bwrap: synthetic failure\n"}},
              {"ordinary banner", 1, {:parse_error, "ordinary banner\n"}},
              {"Error: insufficient_quota", 0, :quota_exceeded}
            ] do
          File.write!(ctx.fake_bwrap, "#!/bin/sh\nprintf '%s\\n' '#{line}'\nexit #{exit_code}\n")
          session = sandbox_run(ctx.cwd)
          assert_receive {:turn_ended_with_error, ^session, reason}, @receive_timeout

          if expected == :quota_exceeded do
            assert {:provider_failure, :quota_exceeded, snippet} = reason
            assert snippet =~ "insufficient_quota"
          else
            assert reason == expected
          end

          assert_sandbox_stopped(session)
        end
      end
    end

    test "cleans up and reports one error when opening the sandbox port fails", ctx do
      executable!(ctx.cwd, "fake-claude", "exit 97")
      before = sandbox_run_dirs()

      with_mock LocalSandbox, [:passthrough],
        required?: fn -> true end,
        prepare: fn request ->
          {:ok, launch} = :meck.passthrough([request])
          {:ok, %{launch | executable: Path.join(ctx.dir, "missing-launcher")}}
        end do
        session = sandbox_run(ctx.cwd)
        assert_receive {:turn_ended_with_error, ^session, {:spawn_failed, _}}, @receive_timeout
        assert_sandbox_stopped(session)
        refute_received {:turn_ended_with_error, ^session, _}
        refute_received {:session_started, ^session}
      end

      assert sandbox_run_dirs() == before
    end

    test "cancels and cleans up while a setup line is held", ctx do
      executable!(ctx.cwd, "fake-claude", "exit 97")
      File.write!(ctx.fake_bwrap, "#!/bin/sh\nprintf 'bwrap: pending\\n'\nexec sleep 30\n")
      before = sandbox_run_dirs()

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        session = sandbox_run(ctx.cwd)
        assert_receive {:turn_progress, ^session, _}, @receive_timeout
        assert :ok = Cympho.AdapterSessions.cancel_and_wait(session, :operator_stop, 10_000)

        assert_receive {:turn_ended_with_error, ^session, {:cancelled, :operator_stop}},
                       @receive_timeout
      end

      assert sandbox_run_dirs() == before
    end

    test "stall and wall-clock timeouts still apply while a setup line is held", ctx do
      executable!(ctx.cwd, "fake-claude", "exit 97")
      File.write!(ctx.fake_bwrap, "#!/bin/sh\nprintf 'bwrap: pending\\n'\nexec sleep 30\n")

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        for {opts, reason} <- [
              {[stall_timeout: 1_500], :stall_timeout},
              {[max_run_ms: 1_500], :max_run_timeout}
            ] do
          session = sandbox_run(ctx.cwd, opts)
          assert_receive {:turn_progress, ^session, _}, @receive_timeout
          assert_receive {:turn_ended_with_error, ^session, ^reason}, @receive_timeout
          assert_sandbox_stopped(session)
        end
      end
    end

    test "caps pending setup output without reporting its raw text", ctx do
      executable!(ctx.cwd, "fake-claude", "exit 97")

      File.write!(ctx.fake_bwrap, ~S"""
      #!/bin/sh
      printf 'bwrap: synthetic setup text\n'
      while true; do printf 'more synthetic setup text\n'; done
      """)

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        session = sandbox_run(ctx.cwd, max_output_bytes: 256)

        assert_receive {:turn_ended_with_error, ^session, {:output_limit_exceeded, 256, ""}},
                       @receive_timeout

        assert_sandbox_stopped(session)
      end
    end
  end

  # A stand-in Claude CLI that prints `result` with billed usage and cost, then
  # exits when `exit: true`, else keeps running.
  defp run_billed_claude!(result, opts \\ []) do
    tmp_dir =
      Path.join(System.tmp_dir!(), "cympho-agent-runner-billed-#{System.unique_integer()}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    billed =
      result
      |> Jason.decode!()
      |> Map.merge(%{
        "usage" => %{"input_tokens" => 1000, "output_tokens" => 200},
        "total_cost_usd" => 0.12
      })
      |> Jason.encode!()

    command = Path.join(tmp_dir, "fake-claude")

    tail =
      case opts[:exit] do
        nil -> "exec sleep 30"
        true -> "exit 0"
        code -> "exit #{code}"
      end

    File.write!(command, "#!#{@probe_shell}\nprintf '%s\\n' '#{billed}'\n#{tail}\n")
    File.chmod!(command, 0o755)

    session_id =
      AgentRunner.run(
        %{id: "billed-command", title: "Billed", description: "Billed"},
        "agent-1",
        self(),
        cwd: tmp_dir,
        config: %{"command" => command},
        env: %{"ANTHROPIC_API_KEY" => "test-key"},
        stall_timeout: Keyword.get(opts, :stall_timeout, 30_000),
        max_run_ms: 60_000
      )

    on_exit(fn -> :ok = Cympho.AdapterSessions.cancel_and_wait(session_id, :test_cleanup) end)
    assert_receive {:session_started, ^session_id}, @receive_timeout
    session_id
  end

  # A stand-in Claude CLI that prints one JSON line and exits 0.
  defp run_result_claude!(json) do
    tmp_dir =
      Path.join(System.tmp_dir!(), "cympho-agent-runner-result-#{System.unique_integer()}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    File.write!(Path.join(tmp_dir, "result.json"), json <> "\n")
    command = Path.join(tmp_dir, "fake-claude")
    File.write!(command, "#!#{@probe_shell}\nexec cat ./result.json\n")
    File.chmod!(command, 0o755)

    session_id =
      AgentRunner.run(
        %{id: "result-command", title: "Result", description: "Result"},
        "agent-1",
        self(),
        cwd: tmp_dir,
        config: %{"command" => command},
        env: %{"ANTHROPIC_API_KEY" => "test-key"},
        stall_timeout: 5_000
      )

    on_exit(fn ->
      assert :ok =
               Cympho.AdapterSessions.cancel_and_wait(session_id, :test_cleanup, @receive_timeout)
    end)

    assert_receive {:session_started, ^session_id}, @receive_timeout
    session_id
  end

  # Releases a fake CLI held on `gate` once the runner has reported the first
  # chunk, so the CLI's next write arrives as its own chunk.
  defp release_after_first_progress(session_id, gate) do
    assert_receive {:turn_progress, ^session_id, _progress}, @receive_timeout
    File.touch!(gate)
  end

  # A CLI that writes `prefix` plus the first half of a run secret, waits for
  # `gate` so the port delivers it as its own chunk, then writes the rest of
  # the line and keeps running.
  defp split_secret_command(issue, prefix) do
    tmp_dir = managed_checkout!(issue.id)

    secret = "plain-chunk-sentinel-value-0123"
    {first, rest} = String.split_at(secret, 12)
    command = Path.join(tmp_dir, "fake-claude")
    gate = Path.join(tmp_dir, "go")

    File.write!(command, """
    #!#{@probe_shell}
    printf '%s' '#{prefix} #{first}'
    while [ ! -e '#{gate}' ]; do sleep 0.01; done
    printf '%s\\n' '#{rest} done'
    sleep 5
    """)

    File.chmod!(command, 0o755)

    context = %Cympho.RuntimeContext{
      issue_id: issue.id,
      agent_id: "agent-1",
      adapter: :claude_code,
      adapter_config: %{},
      cwd: tmp_dir,
      env: %{"DEPLOY_VALUE" => secret},
      secret_keys: ["DEPLOY_VALUE"]
    }

    {command, context, secret, gate}
  end

  defp write_resume_probe!(dir) do
    command = Path.join(dir, "fake-claude")

    File.write!(
      command,
      """
      #!#{@probe_shell}
      case " $* " in
        *" --resume "*) text="resume" ;;
        *) text="fresh" ;;
      esac
      printf '{"type":"result","content":[{"type":"text","text":"%s"}]}\\n' "$text"
      """
    )

    File.chmod!(command, 0o755)
    command
  end

  defp write_permission_probe!(dir) do
    command = Path.join(dir, "fake-claude-permissions")

    File.write!(
      command,
      """
      #!#{@probe_shell}
      case " $* " in
        *" --permission-mode plan "*" --dangerously-skip-permissions "*|*" --dangerously-skip-permissions "*" --permission-mode plan "*)
          exit 9
          ;;
        *" --permission-mode plan "*)
          text="read-only"
          ;;
        *" --dangerously-skip-permissions "*)
          text="writable"
          ;;
        *)
          exit 9
          ;;
      esac
      printf '{"type":"result","content":[{"type":"text","text":"%s"}]}\\n' "$text"
      """
    )

    File.chmod!(command, 0o755)
    command
  end

  defp resume_probe_text(%{"content" => [%{"text" => text} | _]}), do: text
  defp resume_probe_text(_result), do: nil

  defp test_cli_alive?(cwd, os_pid) do
    if @linux? do
      # Inspect host cwd links; the PID written inside the sandbox is not a host PID.
      Enum.any?(Path.wildcard("/proc/[0-9]*/cwd", match_dot: false), fn path ->
        File.read_link(path) == {:ok, cwd}
      end)
    else
      os_process_alive?(os_pid)
    end
  end

  defp os_process_alive?(os_pid) do
    match?({_output, 0}, System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true))
  end

  defp managed_checkout!(issue_id) do
    cwd = Workspace.workspace_path(issue_id)
    File.mkdir_p!(cwd)
    on_exit(fn -> File.rm_rf!(cwd) end)
    cwd
  end

  defp new_test_dir!(name) do
    path = Path.join(System.tmp_dir!(), "cympho-agent-runner-#{name}-#{System.unique_integer()}")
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

  defp sandbox_run(cwd, opts \\ []) do
    {issue, opts} = Keyword.pop(opts, :issue, %{id: "sandbox-probe"})
    {agent_id, opts} = Keyword.pop(opts, :agent_id, "agent-1")

    AgentRunner.run(
      issue,
      agent_id,
      self(),
      Keyword.merge(
        [
          cwd: cwd,
          config: %{"command" => Path.join(cwd, "fake-claude")},
          budgeted_prompt: "test prompt",
          env: %{ANTHROPIC_API_KEY: "test-key"},
          stall_timeout: 5_000
        ],
        opts
      )
    )
  end

  defp assert_sandbox_refusal(session, reason) do
    assert_receive {:turn_ended_with_error, ^session, ^reason}, @receive_timeout
    assert_sandbox_stopped(session)
    refute_received {:session_started, ^session}
  end

  defp assert_sandbox_stopped(session) do
    assert :ok = Cympho.AdapterSessions.wait_for_exit(session)
    refute Cympho.AdapterSessions.registered?(session)
  end

  defp recorded_args(ctx), do: recorded_tokens(ctx, "argv")

  defp recorded_tokens(ctx, file) do
    data = File.read!(Path.join(ctx.dir, file))
    Enum.drop(:binary.split(data, <<0>>, [:global]), -1)
  end

  defp triples(tokens), do: Enum.chunk_every(tokens, 3, 1, :discard)

  defp sandbox_home(ctx) do
    ["--bind", path, "/home/cympho"] =
      ctx |> recorded_args() |> triples() |> Enum.find(&match?(["--bind", _, "/home/cympho"], &1))

    path
  end

  defp sandbox_run_dir(ctx), do: ctx |> sandbox_home() |> Path.dirname()

  defp sandbox_run_dirs do
    case LocalSandbox.remembered_root() do
      nil -> []
      root -> Path.wildcard(Path.join(root, "runs/run-*"))
    end
  end

  defp eventually(fun, attempts \\ 20) do
    cond do
      fun.() ->
        true

      attempts <= 1 ->
        false

      true ->
        Process.sleep(25)
        eventually(fun, attempts - 1)
    end
  end
end
