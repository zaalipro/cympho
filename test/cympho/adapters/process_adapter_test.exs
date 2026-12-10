defmodule Cympho.Adapters.ProcessAdapterTest do
  use ExUnit.Case, async: false

  import Mock

  alias Cympho.AdapterSessions
  alias Cympho.Adapters.{Bubblewrap, LocalSandbox, ProcessAdapter}
  alias Cympho.RuntimeAdmission
  alias Cympho.Workspace

  @linux? :os.type() == {:unix, :linux}
  @receive_timeout 5_000
  @issue %{
    id: "issue-1",
    title: "Prompt Arg Feature",
    description: "Exercise prompt argument forwarding.",
    status: :todo,
    priority: :medium
  }

  test "an output flood fails at the configured cap after reaping its child" do
    workspace = new_test_dir!("flood")
    pid_path = Path.join(workspace, "child.pid")
    go_path = Path.join(workspace, "go")
    sleep = fixture_sleep()

    server =
      start_supervised!(
        {RuntimeAdmission, name: nil, max_total_runs: 1, max_local_runs: 1, memory_check?: false}
      )

    assert {:ok, token} = RuntimeAdmission.checkout(ProcessAdapter, server)

    with_fake_command(
      "flood-agent",
      "echo $$ > #{pid_path}\nwhile [ ! -e #{go_path} ]; do #{sleep} 0.01; done\nwhile :; do printf 'tail-marker-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n'; done",
      fn workspace ->
        session_id =
          ProcessAdapter.run(@issue, "agent-1", self(),
            cwd: workspace,
            config: %{"command" => "flood-agent", "timeout" => 2_000},
            max_output_bytes: 16_384,
            runtime_admission_claim: {token, server, :local_process}
          )

        assert_receive {:session_started, ^session_id}, 3_000
        assert wait_until(fn -> File.exists?(pid_path) end)
        assert RuntimeAdmission.snapshot(server).total_running == 1

        assert {:error, :total_slots_exhausted} =
                 RuntimeAdmission.available(ProcessAdapter, server)

        if @linux?, do: assert(test_cli_alive?(workspace, nil))
        File.write!(go_path, "go")

        assert_receive {:turn_ended_with_error, ^session_id,
                        {:output_limit_exceeded, 16_384, tail}},
                       5_000

        assert byte_size(tail) <= 8_192
        assert tail =~ "tail-marker"
        refute_receive {:turn_completed, ^session_id, _}, 100
        assert File.exists?(pid_path)
        child_pid = pid_path |> File.read!() |> String.trim()

        if @linux? do
          refute test_cli_alive?(workspace, child_pid)
        else
          assert {_output, code} =
                   System.cmd("/bin/kill", ["-0", child_pid], stderr_to_stdout: true)

          assert code != 0
        end

        assert wait_until(fn -> not Cympho.AdapterSessions.registered?(session_id) end)
        assert wait_until(fn -> RuntimeAdmission.snapshot(server).total_running == 0 end)
        assert :ok = RuntimeAdmission.available(ProcessAdapter, server)
      end,
      workspace
    )
  end

  test "passes model and prompt through argv templates without requiring stdin" do
    with_fake_command(
      "fake-agent",
      """
      for arg in "$@"; do
        printf 'ARG:%s\\n' "$arg"
      done
      """,
      fn workspace ->
        session_id =
          ProcessAdapter.run(@issue, "agent-1", self(),
            cwd: workspace,
            config: %{
              "command" => "fake-agent",
              "timeout" => 5_000,
              "model" => "kimi-code/kimi-for-coding",
              "model_arg_template" => ["-m", "{{model}}"],
              "prompt_arg_template" => ["-p", "{{prompt}}"],
              "prompt_stdin" => false
            }
          )

        assert_receive {:session_started, ^session_id}, 5_000
        assert_receive {:turn_completed, ^session_id, result}, 6_000

        assert result.output =~ "ARG:-m"
        assert result.output =~ "ARG:kimi-code/kimi-for-coding"
        assert result.output =~ "ARG:-p"
        assert result.output =~ "Prompt Arg Feature"
      end
    )
  end

  test "summarizes newline-delimited JSON messages" do
    with_fake_command(
      "fake-jsonl-agent",
      """
      printf '{"text":"first"}\\n'
      printf '{"text":"second"}\\n'
      """,
      fn workspace ->
        session_id =
          ProcessAdapter.run(@issue, "agent-1", self(),
            cwd: workspace,
            config: %{"command" => "fake-jsonl-agent", "timeout" => 5_000}
          )

        assert_receive {:session_started, ^session_id}, 5_000
        assert_receive {:turn_completed, ^session_id, result}, 6_000

        assert result.output == "first\nsecond"
        assert [%{"text" => "first"}, %{"text" => "second"}] = result.messages
      end
    )
  end

  test "the codex preset runs JSON mode and returns Codex's final message and usage" do
    with_fake_command(
      "codex",
      """
      case " $* " in
        *" --json "*) ;;
        *) echo 'Finished without JSON.'; exit 0 ;;
      esac
      echo 'Reading prompt from stdin...' >&2
      printf '%s\\n' '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"All done."}}'
      printf '%s\\n' '{"type":"turn.completed","usage":{"input_tokens":120,"cached_input_tokens":100,"output_tokens":7}}'
      """,
      fn workspace ->
        # A hire persisted before the preset gained --json still runs in JSON mode.
        config =
          "process-codex"
          |> Cympho.RuntimeProfiles.config()
          |> Map.update!("args", &List.delete(&1, "--json"))

        session_id = ProcessAdapter.run(@issue, "agent-1", self(), cwd: workspace, config: config)

        assert_receive {:turn_completed, ^session_id, result}, 6_000
        assert result["result"] == "All done."

        assert result["usage"] == %{
                 "input_tokens" => 120,
                 "cached_input_tokens" => 100,
                 "output_tokens" => 7
               }
      end
    )
  end

  test "a codex preset run that prints no JSONL event says how to fix the command" do
    config = Cympho.RuntimeProfiles.config("process-codex")

    # Plain text, nothing at all, and whitespace only.
    for script <- ["echo 'Finished without JSON.'", "true", "printf '  \\n \\n'"] do
      with_fake_command("codex", script, fn workspace ->
        session_id = ProcessAdapter.run(@issue, "agent-1", self(), cwd: workspace, config: config)

        assert_receive {:turn_ended_with_error, ^session_id,
                        {:parse_error,
                         "codex exec --json produced no JSONL events; " <>
                           "use codex-cli 0.44.0+ and make wrappers forward --json"}},
                       6_000
      end)
    end
  end

  @codex_usage_events """
  printf '%s\\n' '{"type":"turn.started"}'
  printf '%s\\n' '{"type":"turn.completed","usage":{"input_tokens":120,"cached_input_tokens":100,"output_tokens":7}}'
  """
  @codex_usage %{"input_tokens" => 120, "cached_input_tokens" => 100, "output_tokens" => 7}

  test "codex preset failures still report the usage Codex already reported" do
    config = Cympho.RuntimeProfiles.config("process-codex")

    # A non-zero exit, and a turn with usage but no final agent message.
    for {script, expected} <- [
          {@codex_usage_events <> "exit 3", :exit_code},
          {@codex_usage_events, :parse_error}
        ] do
      with_fake_command("codex", script, fn workspace ->
        session_id = ProcessAdapter.run(@issue, "agent-1", self(), cwd: workspace, config: config)

        assert_receive {:turn_ended_with_error, ^session_id, reason, %{"usage" => @codex_usage}},
                       6_000

        assert elem(reason, 0) == expected
      end)
    end
  end

  test "a codex preset output-limit failure keeps usage completed by the chunk that crossed the limit" do
    started = ~s({"type":"turn.started"})

    completed =
      ~s({"type":"turn.completed","usage":{"input_tokens":120,"cached_input_tokens":100,"output_tokens":7}})

    # The relay passes limit + 1 bytes, so the usage event's closing brace is
    # the byte past the limit: only the over-limit chunk completes the event.
    limit = byte_size(started) + 1 + byte_size(completed) - 1

    with_fake_command(
      "codex",
      "printf '%s\\n' '#{started}' '#{completed}' 'more output'",
      fn workspace ->
        config = Cympho.RuntimeProfiles.config("process-codex")

        session_id =
          ProcessAdapter.run(@issue, "agent-1", self(),
            cwd: workspace,
            config: config,
            max_output_bytes: limit
          )

        assert_receive {:turn_ended_with_error, ^session_id,
                        {:output_limit_exceeded, ^limit, _tail}, %{"usage" => @codex_usage}},
                       6_000
      end
    )
  end

  test "cancelling a codex preset run reports the usage Codex already reported" do
    started = ~s({"type":"turn.started"})

    completed =
      ~s({"type":"turn.completed","usage":{"input_tokens":120,"cached_input_tokens":100,"output_tokens":7}})

    # Each event line plus its newline.
    fixture_bytes = byte_size(started) + byte_size(completed) + 2

    # Progress reports are throttled by default; unthrottled, every report
    # carries the bytes received so far.
    original = Application.get_env(:cympho, :adapter_progress_interval_ms)
    Application.put_env(:cympho, :adapter_progress_interval_ms, 0)

    on_exit(fn ->
      if original,
        do: Application.put_env(:cympho, :adapter_progress_interval_ms, original),
        else: Application.delete_env(:cympho, :adapter_progress_interval_ms)
    end)

    # The fake command's PATH holds only itself, so name sleep absolutely.
    sleep = fixture_sleep()
    script = "printf '%s\\n' '#{started}' '#{completed}'\nexec #{sleep} 30"

    with_fake_command("codex", script, fn workspace ->
      config = Cympho.RuntimeProfiles.config("process-codex")
      session_id = ProcessAdapter.run(@issue, "agent-1", self(), cwd: workspace, config: config)

      # Once the reported bytes cover the fixture, the adapter holds the
      # usage event, so the cancel cannot race the pipe.
      await_reported_bytes(session_id, fixture_bytes)
      assert :ok = Cympho.AdapterSessions.cancel(session_id, :usage_test)

      assert_receive {:turn_ended_with_error, ^session_id, {:cancelled, :usage_test},
                      %{"usage" => @codex_usage}},
                     6_000
    end)
  end

  test "preserves UTF-8 process output for multilingual delivery text" do
    expected =
      <<0xE7, 0x8A, 0xB6, 0xE6, 0x80, 0x81, 0xE6, 0x9B, 0xB4, 0xE6, 0x96, 0xB0, 0x20, 0xF0, 0x9F,
        0x9A, 0x80>>

    with_fake_command(
      "fake-unicode-agent",
      """
      printf '\\347\\212\\266\\346\\200\\201\\346\\233\\264\\346\\226\\260 \\360\\237\\232\\200'
      """,
      fn workspace ->
        session_id =
          ProcessAdapter.run(@issue, "agent-1", self(),
            cwd: workspace,
            config: %{
              "command" => "fake-unicode-agent",
              "timeout" => 5_000,
              "prompt_stdin" => false
            }
          )

        assert_receive {:session_started, ^session_id}, 5_000
        assert_receive {:turn_completed, ^session_id, result}, 6_000

        assert String.valid?(result.output)
        assert result.output == expected
        assert result.raw == expected
      end
    )
  end

  test "normalizes malformed process bytes before parsing output" do
    replacement = <<0xEF, 0xBF, 0xBD>>

    with_fake_command(
      "fake-invalid-bytes-agent",
      """
      printf 'prefix\\377suffix'
      """,
      fn workspace ->
        session_id =
          ProcessAdapter.run(@issue, "agent-1", self(),
            cwd: workspace,
            config: %{
              "command" => "fake-invalid-bytes-agent",
              "timeout" => 5_000,
              "prompt_stdin" => false
            }
          )

        assert_receive {:session_started, ^session_id}, 5_000
        assert_receive {:turn_completed, ^session_id, result}, 6_000

        assert String.valid?(result.output)
        assert result.output == "prefix" <> replacement <> "suffix"
        assert result.raw == result.output
      end
    )
  end

  test "treats provider rate-limit text on exit zero as an adapter error" do
    with_fake_command(
      "fake-rate-limited-agent",
      """
      printf 'HTTP 429 Too Many Requests: rate limit exceeded'
      exit 0
      """,
      fn workspace ->
        session_id =
          ProcessAdapter.run(@issue, "agent-1", self(),
            cwd: workspace,
            config: %{"command" => "fake-rate-limited-agent", "timeout" => 5_000}
          )

        assert_receive {:session_started, ^session_id}, 5_000

        assert_receive {:turn_ended_with_error, ^session_id,
                        {:provider_failure, :rate_limited, snippet}},
                       6_000

        assert snippet =~ "429"
        refute_receive {:turn_completed, ^session_id, _result}, 100
      end
    )
  end

  test "redacts a run secret that spans the provider failure snippet cut" do
    secret = "plain-deploy-sentinel-" <> String.duplicate("Q", 20)
    output = "rate limit exceeded " <> String.duplicate("x", 470) <> " " <> secret <> " done"

    issue = %{@issue | id: Ecto.UUID.generate()}
    workspace = managed_checkout!(issue.id)

    command = executable!(workspace, "fake-boundary-agent", "printf '%s' '#{output}'\nexit 0")

    session_id =
      ProcessAdapter.run(issue, "agent-1", self(),
        cwd: workspace,
        config: %{"command" => command, "timeout" => 5_000},
        runtime_context: secret_context(issue, workspace, %{"DEPLOY_VALUE" => secret})
      )

    assert_receive {:turn_ended_with_error, ^session_id,
                    {:provider_failure, :rate_limited, snippet}},
                   6_000

    refute snippet =~ "plain-dep"
    assert snippet =~ "[REDACTE"
  end

  test "an output limit tail does not start partway through a secret" do
    secret = "plain-deploy-sentinel-" <> String.duplicate("Q", 178)
    line = String.duplicate("x", 700) <> secret

    with_fake_command(
      "fake-capped-agent",
      "printf '%s\\n' '#{line}'\nwhile :; do printf 'yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\\n'; done",
      fn workspace ->
        session_id =
          ProcessAdapter.run(@issue, "agent-1", self(),
            cwd: workspace,
            config: %{"command" => "fake-capped-agent", "timeout" => 5_000},
            max_output_bytes: 9_000
          )

        assert_receive {:turn_ended_with_error, ^session_id,
                        {:output_limit_exceeded, 9_000, tail}},
                       6_000

        refute tail =~ "QQQQ"
        assert String.starts_with?(tail, "yyy")
      end
    )
  end

  test "an output limit tail does not end partway through a secret" do
    secret = "plain-deploy-sentinel-" <> String.duplicate("Q", 60)
    line = String.duplicate("x", 970) <> secret

    # 11 + 970 bytes leave room for only part of the secret before the
    # relay's limit + 1 cut at byte 1_001.
    with_fake_command(
      "fake-end-capped-agent",
      "printf 'first line\\n%s\\n' '#{line}'\nsleep 5",
      fn workspace ->
        session_id =
          ProcessAdapter.run(@issue, "agent-1", self(),
            cwd: workspace,
            config: %{"command" => "fake-end-capped-agent", "timeout" => 5_000},
            max_output_bytes: 1_000
          )

        assert_receive {:turn_ended_with_error, ^session_id,
                        {:output_limit_exceeded, 1_000, tail}},
                       6_000

        assert tail == "first line\n"
      end
    )
  end

  test "cancels a running local process through adapter sessions" do
    workspace = new_test_dir!("cancel-order")
    pid_file = Path.join(workspace, "child.pid")
    sleep = fixture_sleep()

    session_id =
      ProcessAdapter.run(@issue, "agent-1", self(),
        cwd: workspace,
        config: %{
          "command" => "/bin/sh",
          "args" => [
            "-c",
            "trap '' TERM; echo $$ > '#{pid_file}'; printf ready; #{sleep} 30; printf should-not-finish"
          ],
          "timeout" => 30_000,
          "prompt_stdin" => false
        }
      )

    assert_receive {:session_started, ^session_id}, 3_000
    assert_receive {:turn_progress, ^session_id, _progress}, 1_000
    os_pid = pid_file |> File.read!() |> String.trim()
    assert test_cli_alive?(workspace, os_pid)
    assert Cympho.AdapterSessions.registered?(session_id)
    assert :ok = Cympho.AdapterSessions.cancel(session_id, :test_stop)

    assert_receive {:turn_ended_with_error, ^session_id, {:cancelled, :test_stop}}, 1_000

    refute test_cli_alive?(workspace, os_pid),
           "terminal cancellation arrived before OS child exit"

    refute_receive {:turn_completed, ^session_id, _result}, 200
  end

  test "timeout error is delivered only after the OS child exits" do
    workspace = new_test_dir!("timeout-order")
    pid_file = Path.join(workspace, "child.pid")
    sleep = fixture_sleep()

    session_id =
      ProcessAdapter.run(@issue, "agent-1", self(),
        cwd: workspace,
        config: %{
          "command" => "/bin/sh",
          "args" => [
            "-c",
            "trap '' TERM; echo $$ > '#{pid_file}'; printf ready; #{sleep} 30"
          ],
          "timeout" => 500,
          "prompt_stdin" => false
        }
      )

    assert_receive {:session_started, ^session_id}, 3_000
    assert_receive {:turn_progress, ^session_id, _progress}, 1_000
    os_pid = pid_file |> File.read!() |> String.trim()
    assert test_cli_alive?(workspace, os_pid)

    assert_receive {:turn_ended_with_error, ^session_id, :timeout}, 3_000
    refute test_cli_alive?(workspace, os_pid), "terminal timeout arrived before OS child exit"
  end

  test "completion is delivered only after the OS child exits" do
    workspace = new_test_dir!("completion-order")
    pid_file = Path.join(workspace, "child.pid")

    session_id =
      ProcessAdapter.run(@issue, "agent-1", self(),
        cwd: workspace,
        config: %{
          "command" => "/bin/sh",
          "args" => ["-c", "echo $$ > '#{pid_file}'; printf done"],
          "timeout" => 5_000,
          "prompt_stdin" => false
        }
      )

    assert_receive {:session_started, ^session_id}, 3_000
    assert_receive {:turn_completed, ^session_id, %{output: "done"}}, 3_000
    os_pid = pid_file |> File.read!() |> String.trim()
    refute test_cli_alive?(workspace, os_pid), "terminal completion arrived before OS child exit"
  end

  test "does not inherit parent environment while adding runtime issue variables" do
    workspace = new_test_dir!("run-env")
    original = System.get_env("CYMPHO_PARENT_ENV_TEST")
    System.put_env("CYMPHO_PARENT_ENV_TEST", "from-parent")

    try do
      session_id =
        ProcessAdapter.run(@issue, "agent-1", self(),
          cwd: workspace,
          config: %{
            "command" => "/bin/sh",
            "args" => ["-c", "printf '%s|%s' \"$CYMPHO_PARENT_ENV_TEST\" \"$ISSUE_ID\""],
            "timeout" => 5_000,
            "prompt_stdin" => false
          }
        )

      assert_receive {:session_started, ^session_id}, 3_000
      assert_receive {:turn_completed, ^session_id, result}, 1_000
      refute result.output =~ "from-parent"
      assert result.output == "|#{@issue.id}"
    after
      if original do
        System.put_env("CYMPHO_PARENT_ENV_TEST", original)
      else
        System.delete_env("CYMPHO_PARENT_ENV_TEST")
      end
    end
  end

  test "health check does not inherit the parent environment" do
    env_path =
      Path.join(
        System.tmp_dir!(),
        "cympho-process-health-env-#{System.unique_integer([:positive])}"
      )

    original = System.get_env("CYMPHO_PARENT_ENV_TEST")
    System.put_env("CYMPHO_PARENT_ENV_TEST", "from-parent")

    try do
      with_mock LocalSandbox, [:passthrough], required?: fn -> false end do
        assert %{status: :healthy} =
                 ProcessAdapter.health_check(%{
                   "command" => "/bin/sh",
                   "args" => [
                     "-c",
                     "printf '%s|%s' \"$CYMPHO_PARENT_ENV_TEST\" \"${PATH:+path}\" > #{env_path}"
                   ],
                   "cwd" => System.tmp_dir!()
                 })

        assert File.read!(env_path) == "|path"
      end
    after
      File.rm(env_path)

      if original do
        System.put_env("CYMPHO_PARENT_ENV_TEST", original)
      else
        System.delete_env("CYMPHO_PARENT_ENV_TEST")
      end
    end
  end

  test "an absolute deadline kills a subprocess that keeps talking past its stall timeout" do
    original = Application.get_env(:cympho, :adapter_max_run_ms)
    Application.put_env(:cympho, :adapter_max_run_ms, 700)

    on_exit(fn ->
      if original do
        Application.put_env(:cympho, :adapter_max_run_ms, original)
      else
        Application.delete_env(:cympho, :adapter_max_run_ms)
      end
    end)

    # with_fake_command/3 replaces PATH with the temp dir, so the script needs
    # an absolute sleep — and PortKiller must not depend on PATH either, or the
    # subprocess this test kills would survive as a CPU-burning orphan.
    sleep = fixture_sleep()

    workspace = new_test_dir!("chatty")
    pid_file = Path.join(workspace, "child.pid")

    with_fake_command(
      "chatty-agent",
      """
      echo $$ > '#{pid_file}'
      while true; do
        printf 'still working\\n'
        #{sleep} 0.1
      done
      """,
      fn workspace ->
        assert_chatty_process_reaped(workspace, pid_file)
      end,
      workspace
    )
  end

  test "a subprocess does not outlive the orchestrator that owns it" do
    sleep = fixture_sleep()

    workspace = new_test_dir!("owner")
    pid_file = Path.join(workspace, "child.pid")

    # A brutally killed orchestrator never runs its cancel path, and every
    # recovery step from there is a database write. Nothing signalled the
    # worker, so the CLI kept running in a workspace the next dispatch reuses.
    owner = spawn(fn -> Process.sleep(:infinity) end)

    with_fake_command(
      "owned-agent",
      """
      echo $$ > '#{pid_file}'
      #{sleep} 30
      """,
      fn workspace ->
        _session_id =
          ProcessAdapter.run(@issue, "agent-1", owner,
            cwd: workspace,
            config: %{
              "command" => "owned-agent",
              "timeout" => 30_000,
              "prompt_stdin" => false
            }
          )

        assert wait_until(fn -> File.exists?(pid_file) end)
        os_pid = pid_file |> File.read!() |> String.trim()
        assert test_cli_alive?(workspace, os_pid)

        Process.exit(owner, :kill)

        assert wait_until(fn -> not test_cli_alive?(workspace, os_pid) end),
               "the subprocess (#{os_pid}) outlived the orchestrator that owned it"
      end,
      workspace
    )
  end

  defp wait_until(fun, attempts \\ 40) do
    cond do
      fun.() -> true
      attempts <= 1 -> false
      true -> Process.sleep(50) && wait_until(fun, attempts - 1)
    end
  end

  defp assert_chatty_process_reaped(workspace, pid_file, attempts \\ 5)

  defp assert_chatty_process_reaped(_workspace, _pid_file, 0) do
    flunk("the subprocess did not publish its PID before five absolute-deadline attempts")
  end

  defp assert_chatty_process_reaped(workspace, pid_file, attempts) do
    File.rm(pid_file)

    # The configured timeout is a *stall* timeout and this process never
    # stalls, so before the absolute deadline existed this run could hold its
    # dispatch slot and bill forever. Each attempt retains the exact 700 ms
    # wall-clock cap. A retry only handles a saturated host delaying the OS
    # child until after that cap, before its first shell instruction can publish
    # the PID this test needs for the independent reaping assertion.
    session_id =
      ProcessAdapter.run(@issue, "agent-1", self(),
        cwd: workspace,
        config: %{
          "command" => "chatty-agent",
          "timeout" => 60_000,
          "prompt_stdin" => false
        }
      )

    assert_receive {:session_started, ^session_id}, 5_000
    assert_receive {:turn_ended_with_error, ^session_id, :max_run_timeout}, 6_000
    assert wait_until(fn -> not Cympho.AdapterSessions.registered?(session_id) end)

    case File.read(pid_file) do
      {:ok, contents} when contents != "" ->
        os_pid = String.trim(contents)

        refute test_cli_alive?(workspace, os_pid),
               "terminal max-run timeout arrived before subprocess #{os_pid} exited"

      {:ok, ""} ->
        assert_chatty_process_reaped(workspace, pid_file, attempts - 1)

      {:error, :enoent} ->
        assert_chatty_process_reaped(workspace, pid_file, attempts - 1)

      {:error, reason} ->
        flunk("could not read the subprocess PID file: #{inspect(reason)}")
    end
  end

  defp os_process_alive?(os_pid) do
    match?({_output, 0}, System.cmd("/bin/kill", ["-0", os_pid], stderr_to_stdout: true))
  rescue
    _ -> false
  end

  defp test_cli_alive?(workspace, os_pid) do
    if @linux? do
      # The PID written inside the sandbox is not a host PID.
      Enum.any?(Path.wildcard("/proc/[0-9]*/cwd", match_dot: false), fn path ->
        File.read_link(path) == {:ok, workspace}
      end)
    else
      os_process_alive?(os_pid)
    end
  end

  defp fixture_sleep do
    if @linux?, do: "/usr/bin/sleep", else: System.find_executable("sleep") || "/bin/sleep"
  end

  test "a silent subprocess still fails as a stall, not as a max run" do
    sleep = fixture_sleep()

    with_fake_command(
      "silent-agent",
      "#{sleep} 30\n",
      fn workspace ->
        session_id =
          ProcessAdapter.run(@issue, "agent-1", self(),
            cwd: workspace,
            config: %{
              "command" => "silent-agent",
              "timeout" => 500,
              "prompt_stdin" => false
            }
          )

        assert_receive {:session_started, ^session_id}, 5_000
        assert_receive {:turn_ended_with_error, ^session_id, :timeout}, 6_000
      end
    )
  end

  test "protected prompt input budget overflow prevents command execution and does not fallback to JSON" do
    with_fake_command(
      "overflow-agent",
      "printf 'executed\\n'",
      fn ->
        session_id =
          ProcessAdapter.run(@issue, "agent-1", self(),
            config: %{
              "command" => "overflow-agent",
              "timeout" => 5_000,
              "input_budget_bytes" => 100
            }
          )

        assert_receive {:turn_ended_with_error, ^session_id,
                        {:prompt_input_budget_exceeded, details}},
                       5_000

        assert details.budget_bytes == 100
        refute_receive {:session_started, ^session_id}, 100
        refute_receive {:turn_completed, ^session_id, _result}, 100
      end
    )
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
      adapter: :process,
      adapter_config: %{},
      cwd: cwd
    }

    run = fn selected_config, supplied ->
      ProcessAdapter.run(issue, "agent-1", self(),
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
      session = run.(%{"cwd" => cwd}, context)
      assert_receive {:sandbox_request, ^cwd}, @receive_timeout
      assert_sandbox_refusal(session, :local_isolation_unavailable)

      for {selected_config, supplied} <- [
            {%{"cwd" => other_cwd}, %{context | issue_id: other_id, cwd: other_cwd}},
            {%{"cwd" => child}, %{context | cwd: child}},
            {%{"cwd" => root}, %{context | cwd: root}},
            {%{"cwd" => other_cwd}, %{context | cwd: other_cwd}},
            {%{"cwd" => cwd}, %{cwd: cwd}},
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
      cwd = Path.join(dir, "workspace")
      File.mkdir!(cwd)
      set_test_env("HOME", dir)
      set_test_env("PROCESS_RUN_VALUE", "synthetic-host-value")
      set_test_config(:local_sandbox_tool_roots, [])

      fake =
        executable!(dir, "fake-bwrap", ~S"""
        directory=${0%/*}
        printf '%s\0' "$@" > "$directory/argv"
        printf '%s|%s|%s|%s|%s' "${ISSUE_PAYLOAD+x}" "${ISSUE_ID+x}" "${AGENT_ID+x}" \
          "${PROCESS_RUN_VALUE+x}" "${CYMPHO_PROMPT_FILE+x}" > "$directory/port-env"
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
        """)

      set_test_config(:codex_bwrap_path, fake)
      %{dir: dir, cwd: cwd}
    end

    test "sends the exact private stdin prompt and forwards only the intended run environment",
         ctx do
      command = executable!(ctx.cwd, "agent", "cat > stdin; printf done")
      prompt = "  first 'line'\\\nsecond \"line\" with $cash  "
      run_value = "synthetic run value 'quoted'"

      config = %{
        args: ["first arg", "--example"],
        env: %{
          "PROCESS_RUN_VALUE" => "synthetic-config-value",
          "PROCESS_CONFIG_VALUE" => "configured-only",
          "EMPTY_RUN" => "overridden",
          "CYMPHO_PROMPT_FILE" => "synthetic-prompt-path",
          "HOME" => "synthetic-home",
          "PATH" => "synthetic-path",
          "USER" => "synthetic-user",
          "LOGNAME" => "synthetic-logname"
        },
        model: "chosen-model",
        model_env_key: "ADAPTER_MODEL"
      }

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        session =
          sandbox_run(command, ctx.cwd,
            config: config,
            cwd: ctx.dir,
            budgeted_prompt: prompt,
            env: %{
              "ISSUE_ID" => "override-issue",
              "PROCESS_RUN_VALUE" => run_value,
              "EMPTY_RUN" => "",
              "ADAPTER_MODEL" => "ignored-model"
            }
          )

        assert_receive {:session_started, ^session}, @receive_timeout
        assert_receive {:turn_completed, ^session, %{output: "done"}}, @receive_timeout
        assert File.read!(Path.join(ctx.cwd, "stdin")) == prompt <> "\n"

        args = recorded_tokens(ctx, "argv")
        assert Enum.drop_while(args, &(&1 != "--")) == ["--", command, "first arg", "--example"]
        refute ["--args", "4"] in Enum.chunk_every(args, 2, 1, :discard)
        refute File.exists?(Path.join(ctx.dir, "fd4"))
        assert File.read!(Path.join(ctx.dir, "port-env")) == "||||"

        env =
          ctx
          |> recorded_tokens("fd3")
          |> Enum.chunk_every(3)
          |> Map.new(fn ["--setenv", name, value] -> {name, value} end)

        assert Jason.decode!(env["ISSUE_PAYLOAD"]) == %{
                 "id" => "issue-1",
                 "title" => "Prompt Arg Feature",
                 "description" => "Exercise prompt argument forwarding.",
                 "status" => "todo",
                 "priority" => "medium",
                 "agent_id" => "agent-1"
               }

        assert env["ISSUE_ID"] == "override-issue"
        assert env["AGENT_ID"] == "agent-1"
        assert env["PROCESS_RUN_VALUE"] == run_value
        assert env["PROCESS_CONFIG_VALUE"] == "configured-only"
        assert env["ADAPTER_MODEL"] == "chosen-model"
        refute Map.has_key?(env, "EMPTY_RUN")
        refute Map.has_key?(env, "CYMPHO_PROMPT_FILE")
        assert env["HOME"] == "/home/cympho"
        assert env["PATH"] == "/usr/local/bin:/usr/bin:/bin"
        assert env["USER"] != "synthetic-user"
        assert env["LOGNAME"] != "synthetic-logname"

        refute Enum.any?(args, fn arg ->
                 String.contains?(arg, [
                   env["ISSUE_PAYLOAD"],
                   "override-issue",
                   "agent-1",
                   run_value
                 ])
               end)

        assert_sandbox_stopped(session)
        refute File.exists?(sandbox_run_dir(args))
      end
    end

    test "keeps the templated prompt and model in their arguments, with no prompt on stdin",
         ctx do
      command =
        executable!(ctx.cwd, "process-template-probe", ~S"""
        if LC_ALL=C IFS= read -r -t 1 -d '' -n 1 byte; then printf x > stdin; fi
        printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"done"}}'
        """)

      prompt = "first 'line'\nsecond \"line\" with $cash"

      config = %{
        "args" => ["exec", "arg with space"],
        "process_preset" => "codex",
        "model" => "chosen-model",
        "model_arg_template" => ["--model={{model}}"],
        "prompt_arg_template" => ["--prompt", "{{prompt}}"],
        "prompt_stdin" => false
      }

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        session =
          sandbox_run("./process-template-probe", ctx.cwd,
            config: config,
            budgeted_prompt: prompt
          )

        assert_receive {:turn_completed, ^session, %{"result" => "done"}}, @receive_timeout

        args = recorded_tokens(ctx, "argv")

        assert Enum.drop_while(args, &(&1 != "--")) ==
                 [
                   "--",
                   command,
                   "exec",
                   "arg with space",
                   "--json",
                   "--model=chosen-model",
                   "--prompt",
                   prompt
                 ]

        refute File.exists?(Path.join(ctx.cwd, "stdin"))
        assert_sandbox_stopped(session)
        refute File.exists?(sandbox_run_dir(args))
      end
    end

    test "uses the issue work mode for workspace mounts", ctx do
      command = executable!(ctx.cwd, "agent", "printf done")

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        for {work_mode, flag} <- [
              {%{work_mode: :standard}, "--bind"},
              {%{work_mode: :planning}, "--ro-bind"},
              {%{work_mode: :ask}, "--ro-bind"},
              {%{"work_mode" => "planning"}, "--ro-bind"},
              {%{work_mode: "ask"}, "--ro-bind"},
              {%{"work_mode" => :ask}, "--ro-bind"}
            ] do
          session = sandbox_run(command, ctx.cwd, issue: Map.merge(@issue, work_mode))
          assert_receive {:turn_completed, ^session, %{output: "done"}}, @receive_timeout
          assert_sandbox_stopped(session)
          triples = ctx |> recorded_tokens("argv") |> Enum.chunk_every(3, 1, :discard)
          assert [flag, ctx.cwd, ctx.cwd] in triples
          opposite = if flag == "--bind", do: "--ro-bind", else: "--bind"
          refute [opposite, ctx.cwd, ctx.cwd] in triples
        end
      end
    end

    test "refuses missing prerequisites, missing or linked workspaces, and unmounted commands",
         ctx do
      marker = Path.join(ctx.dir, "ran")
      inside = executable!(ctx.cwd, "agent", "touch '#{marker}'")
      outside = executable!(ctx.dir, "process-host-only-probe", "touch '#{marker}'")
      link = Path.join(ctx.dir, "linked-workspace")
      File.ln_s!(ctx.cwd, link)
      set_test_env("PATH", ctx.dir <> ":" <> System.fetch_env!("PATH"))
      assert System.find_executable("process-host-only-probe") == outside
      before = sandbox_run_dirs()

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        with_mock Bubblewrap, [:passthrough], binary: fn -> nil end do
          assert_sandbox_refusal(sandbox_run(inside, ctx.cwd), :local_isolation_unavailable)
          assert_sandbox_refusal(sandbox_run(inside, nil), :local_workspace_unavailable)
        end

        assert_sandbox_refusal(sandbox_run(inside, link), :local_workspace_unavailable)
        assert_sandbox_refusal(sandbox_run(outside, ctx.cwd), :local_command_unavailable)
      end

      parent = self()

      with_mock LocalSandbox, [:passthrough],
        required?: fn -> true end,
        prepare: fn request ->
          send(parent, {:sandbox_prepare, request})
          :meck.passthrough([request])
        end do
        assert_sandbox_refusal(sandbox_run(inside, nil), :local_workspace_unavailable)
        refute_received {:sandbox_prepare, _}

        assert_sandbox_refusal(
          sandbox_run("process-host-only-probe", ctx.cwd),
          :local_command_unavailable
        )

        assert_received {:sandbox_prepare,
                         %{command: "process-host-only-probe", operator_command?: false}}
      end

      assert sandbox_run_dirs() -- before == []
      refute File.exists?(marker)
      refute File.exists?(Path.join(ctx.dir, "argv"))
    end

    test "reports a plain isolation error for a nonzero bwrap exit, even with a split prefix",
         ctx do
      command = executable!(ctx.cwd, "agent", "exit 97")
      gate = Path.join(ctx.dir, "split-gate")
      before = sandbox_run_dirs()

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        for {body, split?} <- [
              {"printf 'bwrap: synthetic failure\\n'; exit 1", false},
              {"printf bwra; while [ ! -f '#{gate}' ]; do sleep 0.01; done\n" <>
                 "printf 'p: synthetic failure\\n'; exit 1", true}
            ] do
          executable!(ctx.dir, "fake-bwrap", body)
          session = sandbox_run(command, ctx.cwd, config: %{"process_preset" => "codex"})
          assert_receive {:session_started, ^session}, @receive_timeout

          if split? do
            assert_receive {:turn_progress, ^session, %{bytes: 4}}, @receive_timeout
            File.touch!(gate)
          end

          assert_receive {:turn_ended_with_error, ^session, :local_isolation_unavailable},
                         @receive_timeout

          assert_sandbox_stopped(session)
          assert sandbox_run_dirs() -- before == []
        end
      end
    end

    test "setup-looking output on exit zero is ordinary output", ctx do
      command = executable!(ctx.cwd, "agent", "exit 97")
      executable!(ctx.dir, "fake-bwrap", "printf 'bwrap: synthetic success\\n'")
      before = sandbox_run_dirs()

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        session = sandbox_run(command, ctx.cwd)

        assert_receive {:turn_completed, ^session, %{output: "bwrap: synthetic success"}},
                       @receive_timeout

        assert_sandbox_stopped(session)
        assert sandbox_run_dirs() -- before == []
      end
    end

    test "setup-looking output off the sandbox remains an ordinary exit error", ctx do
      command = executable!(ctx.cwd, "agent", "printf 'bwrap: synthetic failure\\n'; exit 1")

      with_mock LocalSandbox, [:passthrough], required?: fn -> false end do
        session = sandbox_run(command, ctx.cwd)

        assert_receive {:turn_ended_with_error, ^session,
                        {:exit_code, 1, "bwrap: synthetic failure\n"}},
                       @receive_timeout

        assert_sandbox_stopped(session)
        refute File.exists?(Path.join(ctx.dir, "argv"))
      end
    end

    test "an output cap hides setup text only when sandboxed", ctx do
      line = "bwrap: line\n"
      body = "printf '%s' '#{String.duplicate(line, 22)}'"
      command = executable!(ctx.cwd, "agent", body)
      executable!(ctx.dir, "fake-bwrap", body)
      before = sandbox_run_dirs()

      for {sandboxed?, expected} <- [{true, ""}, {false, String.duplicate(line, 21)}] do
        with_mock LocalSandbox, [:passthrough], required?: fn -> sandboxed? end do
          session = sandbox_run(command, ctx.cwd, max_output_bytes: 256)

          assert_receive {:turn_ended_with_error, ^session,
                          {:output_limit_exceeded, 256, ^expected}},
                         @receive_timeout

          assert_sandbox_stopped(session)
          assert sandbox_run_dirs() -- before == []
        end
      end
    end

    test "a sandboxed codex nonzero exit keeps usage and removes the run directory", ctx do
      command = executable!(ctx.cwd, "codex", @codex_usage_events <> "exit 3")

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        session = sandbox_run(command, ctx.cwd, config: %{"process_preset" => "codex"})

        assert_receive {:turn_ended_with_error, ^session, {:exit_code, 3, _},
                        %{"usage" => @codex_usage}},
                       @receive_timeout

        run_dir = ctx |> recorded_tokens("argv") |> sandbox_run_dir()
        assert_sandbox_stopped(session)
        refute File.exists?(run_dir)
      end
    end

    test "reaps the sandbox and removes its run directory on cancellation and owner down", ctx do
      command = executable!(ctx.cwd, "agent", "printf 'ready\\n'; exec sleep 30")

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        session = sandbox_run(command, ctx.cwd)
        assert_receive {:turn_progress, ^session, _}, @receive_timeout
        run_dir = ctx |> recorded_tokens("argv") |> sandbox_run_dir()
        assert File.dir?(Path.join(run_dir, "home"))
        assert :ok = AdapterSessions.cancel(session, :test_cancel)

        assert_receive {:turn_ended_with_error, ^session, {:cancelled, :test_cancel}},
                       @receive_timeout

        assert_sandbox_stopped(session)
        refute File.exists?(run_dir)

        parent = self()

        owner =
          spawn(fn ->
            receive do
              {:turn_progress, session, _progress} -> send(parent, {:owned_progress, session})
            end

            Process.sleep(:infinity)
          end)

        on_exit(fn -> Process.exit(owner, :kill) end)
        session = sandbox_run(command, ctx.cwd, recipient: owner)
        assert_receive {:owned_progress, ^session}, @receive_timeout
        run_dir = ctx |> recorded_tokens("argv") |> sandbox_run_dir()
        assert File.dir?(run_dir)
        Process.exit(owner, :kill)
        assert_sandbox_stopped(session)
        refute File.exists?(run_dir)
      end
    end

    test "cleans up a rejected admission start while the worker is still registered", ctx do
      command = executable!(ctx.cwd, "agent", "exec sleep 30")
      parent = self()

      server =
        start_supervised!(
          {RuntimeAdmission,
           name: nil, max_total_runs: 1, max_local_runs: 1, memory_check?: false}
        )

      assert {:ok, token} = RuntimeAdmission.checkout(ProcessAdapter, server)

      with_mocks([
        {RuntimeAdmission, [:passthrough],
         local_process_started: fn _, _ -> {:error, :denied} end},
        {LocalSandbox, [:passthrough],
         required?: fn -> true end,
         cleanup: fn launch ->
           worker = self()
           {:ok, sessions} = AdapterSessions.active_sessions()
           registered? = Enum.any?(sessions, &(&1.pid == worker))
           send(parent, {:sandbox_cleanup, launch.run_dir, registered?})
           :meck.passthrough([launch])
         end}
      ]) do
        session =
          sandbox_run(command, ctx.cwd, runtime_admission_claim: {token, server, :local_process})

        assert_receive {:sandbox_cleanup, run_dir, true}, @receive_timeout
        assert_sandbox_refusal(session, :runtime_admission_start_failed)
        refute File.exists?(run_dir)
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
        assert_receive {:turn_ended_with_error, ^session, _}, @receive_timeout
        assert_sandbox_stopped(session)
        refute_received {:session_started, ^session}
        refute File.exists?(Path.join(ctx.dir, "argv"))
        assert sandbox_run_dirs() -- before == []
      end
    end
  end

  describe "passive Linux health" do
    test "does not execute commands and checks each command form" do
      dir = new_test_dir!("health")
      marker = Path.join(dir, "ran")
      command = executable!(dir, "process-health-probe", "touch '#{marker}'")
      executable!(dir, "which", "touch '#{marker}'; exec /usr/bin/which \"$@\"")
      set_test_config(:local_sandbox_tool_roots, [dir])
      set_test_config(:codex_bwrap_path, "/bin/sh")
      set_test_env("PATH", dir <> ":" <> System.fetch_env!("PATH"))

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        for {config, status, message} <- [
              {%{}, :unhealthy, "No command configured"},
              {%{command: ""}, :unhealthy, "No command configured"},
              {%{command: "./not-present", cwd: dir}, :healthy,
               "Command unverified until workspace launch"},
              {%{"command" => "nested/not-present"}, :healthy,
               "Command unverified until workspace launch"},
              {%{command: command, cwd: dir}, :healthy, "Command available (no health check)"},
              {%{command: "process-health-probe", cwd: dir}, :healthy,
               "Command available (no health check)"},
              {%{command: "process-health-missing"}, :degraded,
               "Command not found in /usr or a listed tool directory"},
              {%{command: Path.join(dir, "missing")}, :degraded,
               "Command not found in /usr or a listed tool directory"},
              {%{command: dir}, :degraded, "Command not found in /usr or a listed tool directory"}
            ] do
          assert %{status: ^status, message: ^message, checked_at: %DateTime{}} =
                   ProcessAdapter.health_check(config)

          assert ProcessAdapter.available?(config) == (status == :healthy)
          refute File.exists?(marker)
        end

        assert ProcessAdapter.available?()
        assert ProcessAdapter.unavailable_reason(%{}) == "command is required"

        reason = ProcessAdapter.unavailable_reason(%{command: "process-health-missing"})

        assert %{category: :missing_binary} =
                 Cympho.Adapters.Error.normalize({:no_adapter_available, [process: reason]},
                   adapter: "process"
                 )

        assert reason ==
                 ~s(command not found in /usr or a listed tool directory: "process-health-missing")
      end
    end

    test "treats a non-string command as missing" do
      set_test_config(:codex_bwrap_path, "/bin/sh")

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        config = %{command: 42}

        assert %{
                 status: :degraded,
                 message: "Command not found in /usr or a listed tool directory"
               } = ProcessAdapter.health_check(config)

        refute ProcessAdapter.available?(config)

        assert ProcessAdapter.unavailable_reason(config) ==
                 "command not found in /usr or a listed tool directory: 42"
      end
    end

    test "a missing prerequisite takes precedence over configured command forms" do
      message = "bubblewrap binary not found; local agent runs require OS-level containment"

      with_mock LocalSandbox, [:passthrough],
        required?: fn -> true end,
        missing_prerequisite: fn -> message end do
        for command <- ["./not-present", "/bin/sh", "sh"] do
          config = %{command: command}
          assert %{status: :degraded, message: ^message} = ProcessAdapter.health_check(config)
          refute ProcessAdapter.available?(config)
          assert ProcessAdapter.unavailable_reason(config) == message
        end

        refute ProcessAdapter.available?()

        assert %{status: :unhealthy, message: "No command configured"} =
                 ProcessAdapter.health_check(%{})

        assert ProcessAdapter.unavailable_reason(%{}) == "command is required"
      end
    end
  end

  defp sandbox_run(command, cwd, opts \\ []) do
    {issue, opts} = Keyword.pop(opts, :issue, @issue)
    {recipient, opts} = Keyword.pop(opts, :recipient, self())
    {config, opts} = Keyword.pop(opts, :config, %{})
    config = Map.merge(%{command: command, cwd: cwd, timeout: @receive_timeout}, config)
    opts = opts |> Keyword.put(:config, config) |> Keyword.put_new(:budgeted_prompt, "probe")
    ProcessAdapter.run(issue, "agent-1", recipient, opts)
  end

  defp assert_sandbox_refusal(session, reason) do
    assert_receive {:turn_ended_with_error, ^session, ^reason}, @receive_timeout
    assert_sandbox_stopped(session)
    refute_received {:session_started, ^session}
    refute_received {:turn_ended_with_error, ^session, _}
    refute_received {:turn_ended_with_error, ^session, _, _}
    refute_received {:turn_completed, ^session, _}
  end

  defp assert_sandbox_stopped(session) do
    assert :ok = AdapterSessions.wait_for_exit(session)
    refute AdapterSessions.registered?(session)
  end

  defp recorded_tokens(ctx, file) do
    ctx.dir |> Path.join(file) |> File.read!() |> :binary.split(<<0>>, [:global]) |> Enum.drop(-1)
  end

  defp sandbox_run_dir(args) do
    ["--bind", home, "/home/cympho"] =
      args
      |> Enum.chunk_every(3, 1, :discard)
      |> Enum.find(&match?(["--bind", _, "/home/cympho"], &1))

    Path.dirname(home)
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

  defp new_test_dir!(label) do
    path =
      Path.join(
        System.tmp_dir!(),
        "cympho-process-#{label}-#{System.unique_integer([:positive])}"
      )

    File.mkdir!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    assert {:ok, real_path} = Bubblewrap.realpath(path)
    real_path
  end

  defp executable!(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/bash\n" <> body <> "\n")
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
    on_exit(fn -> restore_test_config(key, previous) end)
  end

  defp restore_test_config(key, {:ok, value}), do: Application.put_env(:cympho, key, value)
  defp restore_test_config(key, :error), do: Application.delete_env(:cympho, key)

  defp secret_context(issue, workspace, env) do
    %Cympho.RuntimeContext{
      issue_id: issue.id,
      agent_id: "agent-1",
      adapter: :process,
      adapter_config: %{},
      cwd: workspace,
      env: env,
      secret_keys: Map.keys(env)
    }
  end

  defp with_fake_command(command, script, fun, workspace \\ nil) do
    dir =
      Path.join(System.tmp_dir!(), "cympho-process-test-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    File.ln_s!(System.find_executable("python3"), Path.join(dir, "python3"))
    command_path = Path.join(dir, command)
    File.write!(command_path, "#!/bin/sh\n#{script}\n")
    File.chmod!(command_path, 0o755)

    try do
      if is_function(fun, 1) do
        workspace = workspace || new_test_dir!("workspace")
        assert {:ok, tool_root} = Bubblewrap.realpath(dir)
        previous = Application.fetch_env(:cympho, :local_sandbox_tool_roots)
        Application.put_env(:cympho, :local_sandbox_tool_roots, [tool_root])

        try do
          with_path(dir, fn -> fun.(workspace) end)
        after
          restore_test_config(:local_sandbox_tool_roots, previous)
        end
      else
        with_path(dir, fun)
      end
    after
      File.rm_rf!(dir)
    end
  end

  defp await_reported_bytes(session_id, bytes) do
    assert_receive {:turn_progress, ^session_id, %{bytes: reported}}, 6_000
    if reported < bytes, do: await_reported_bytes(session_id, bytes)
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
end
