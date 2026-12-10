defmodule Cympho.LocalCliIsolationTest do
  # Proof on a real Linux kernel that the local agent CLIs run contained under
  # /usr/bin/bwrap. Every test here runs on Linux and none may skip there (CI
  # counts them); off Linux the whole module is skipped.
  use ExUnit.Case, async: false

  import Cympho.LocalSandboxFixture
  import Mock, warn: false

  alias Cympho.Adapters.{Bubblewrap, LocalSandbox}, warn: false
  alias Cympho.PortKiller, warn: false
  alias Cympho.{AdapterSessions, AgentRunner, Workspace}, warn: false
  alias Cympho.Adapters.{CodexAdapter, CursorAdapter, ProcessAdapter}, warn: false

  @moduletag :real_isolation

  unless :os.type() == {:unix, :linux},
    do: @moduletag(skip: "needs Linux bubblewrap and procfs")

  setup do
    # The host layout these tests are written for: the workspace root and
    # the system temp directory are their own canonical paths (no symlinked
    # ancestor the sandbox would mount differently), and the temp directory
    # is under /tmp. A host laid out differently fails here, loudly, instead
    # of surfacing as a listing mismatch inside a containment check.
    File.mkdir_p!(Workspace.workspace_root())

    assert Bubblewrap.realpath(Workspace.workspace_root()) ==
             {:ok, Workspace.workspace_root()},
           "the workspace root #{inspect(Workspace.workspace_root())} is not its own canonical path"

    assert Bubblewrap.realpath(System.tmp_dir!()) == {:ok, System.tmp_dir!()},
           "the system temp directory #{inspect(System.tmp_dir!())} is not its own canonical path"

    assert System.tmp_dir!() == "/tmp" or String.starts_with?(System.tmp_dir!(), "/tmp/"),
           "the system temp directory #{inspect(System.tmp_dir!())} is not under /tmp"

    refute String.starts_with?(System.tmp_dir!() <> "/", Workspace.workspace_root() <> "/"),
           "the system temp directory #{inspect(System.tmp_dir!())} is inside the workspace root"

    previous =
      Map.new(
        [
          :codex_bwrap_path,
          :local_sandbox_tool_roots,
          :adapter_max_run_ms,
          :anthropic_api_key,
          :openclaw_api_key,
          :openai_api_key
        ],
        &{&1, Application.fetch_env(:cympho, &1)}
      )

    previous_env =
      Map.new(~w(HOME USER LOGNAME OPENAI_API_KEY CURSOR_API_KEY), &{&1, System.get_env(&1)})

    home = Path.join(System.tmp_dir!(), "cympho-iso-home-#{Ecto.UUID.generate()}")
    File.mkdir!(home)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:cympho, key, value)
          :error -> Application.delete_env(:cympho, key)
        end
      end

      for {name, value} <- previous_env do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end

      File.rm_rf!(home)
    end)

    # No developer provider file reaches a launch; host_controls!/1 may replace HOME again.
    System.put_env("HOME", home)
    Application.put_env(:cympho, :local_sandbox_tool_roots, [])
    # One hour of absolute run budget (read at runtime by
    # Cympho.Adapters.RunDeadline.default_max_run_ms/0), restored on exit
    # above, so only a test of that budget itself can end a turn on it.
    Application.put_env(:cympho, :adapter_max_run_ms, 3_600_000)

    # Known single-line identity names, so every launch forwards the same two
    # values, and no credential inherited from the host: those are redacted
    # from answers and would change the exact sentences some tests expect.
    System.put_env("USER", "iso-user")
    System.put_env("LOGNAME", "iso-logname")
    for name <- ~w(OPENAI_API_KEY CURSOR_API_KEY), do: System.delete_env(name)

    for key <- [:anthropic_api_key, :openclaw_api_key, :openai_api_key],
        do: Application.delete_env(:cympho, key)

    real_bwrap!()
    :ok
  end

  test "a gated probe through the launcher is contained and leaves no process" do
    workspace = bound_workspace!()
    controls = host_controls!(workspace)

    answer =
      probe_script(
        controls,
        :all,
        [{"ISO_RUN_ONLY", "run-only"}],
        "/usr/local/bin:/usr/bin:/bin"
      ) <> ~S(printf '%s\n' "$iso_report")

    command = stand_in!(workspace, "iso-probe", gate_script("iso-ready", "iso-gate", answer))

    request = %{
      command: command,
      operator_command?: false,
      args: ["first arg", ""],
      workspace: workspace,
      read_only?: false,
      env: %{"ISO_RUN_ONLY" => "run-only"},
      stdin: {:prompt, "iso prompt\nsecond line\n"},
      provider_file?: false,
      home: :disposable,
      output_limit: 65_536
    }

    assert {:ok, launch} = LocalSandbox.prepare(request)
    on_exit(fn -> LocalSandbox.cleanup(launch) end)

    # Recorded at launch; the gated helper shares this one deadline across the
    # ready marker, the identity capture and the witness check.
    launch_deadline = System.monotonic_time(:millisecond) + 10_000

    port =
      Port.open({:spawn_executable, launch.executable}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        args: launch.args,
        env: launch.env,
        cd: launch.cd
      ])

    try do
      identity =
        gated_identity!(self(), command, Path.join(workspace, "iso-ready"), launch_deadline)

      refute gone?(identity.program)
      refute gone?(identity.witness)

      release_gate!(Path.join(workspace, "iso-gate"))
      {output, status} = collect_launch(port, "", 30_000)
      # Raw-port boundary only: no ordering claim is made here. Ordering is
      # asserted by the adapter items on the line after a terminal message.
      assert close_launch_bounded(port, 10_000) == :ok,
             "the launch cleanup did not finish"

      assert gone?(identity),
             "recorded host processes survived the closed launch: #{inspect(identity)}"

      assert status == 0, output

      report = parse_probe(output)
      assert_contained(report, controls, env: ["ISO_RUN_ONLY"], values: ["ISO_RUN_ONLY"])
      identity_names = for name <- ~w(USER LOGNAME), System.get_env(name), do: name

      assert Enum.sort(report["env"] -- ["PWD"]) ==
               Enum.sort(~w(HOME PATH ISO_RUN_ONLY) ++ identity_names)

      assert report["env_checks"] == %{"ISO_RUN_ONLY" => true, "PATH" => true}
      assert report["argv"] == ["first arg", ""]
      assert report["stdin"] == "iso prompt\nsecond line\n"
      assert report["wrote"]
      assert File.exists?(Path.join(workspace, "iso-probe-write"))
    rescue
      e ->
        _ = close_launch_bounded(port, 10_000)
        reraise e, __STACKTRACE__
    catch
      kind, reason ->
        _ = close_launch_bounded(port, 10_000)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  test "a multiline environment value does not satisfy the expected one-line value" do
    # The checkout id ends in "0", so its PWD record holds a trailing "0" byte
    # before the NUL terminator on every run.
    issue_id = String.slice(Ecto.UUID.generate(), 0, 35) <> "0"
    workspace = bound_workspace!(issue_id)
    controls = host_controls!(workspace)

    # The fragment after the probe proves the exact multiline record reached the
    # program's initial environment, apart from the probe's false one-line
    # comparison: record ends (NUL) become newlines, newlines inside values
    # become unit separators, and the hex of that stream, prefixed with a
    # newline, must contain the hex of the exact record. Only a yes/no flag
    # joins the report, after its terminator, and no value is printed.
    iso_multi_pat_hex =
      Base.encode16("\nISO_MULTI=expected" <> <<0x1F>> <> "second line", case: :lower)

    answer =
      probe_script(
        controls,
        :all,
        [{"ISO_MULTI", "expected"}],
        "/usr/local/bin:/usr/bin:/bin"
      ) <>
        "iso_multi_hex=$({ printf '\\n'; tr '\\000\\n' '\\n\\037' < \"/proc/$$/environ\" 2>/dev/null; } | od -An -tx1 -v | tr -d ' \\n')\n" <>
        "case \"$iso_multi_hex\" in *#{iso_multi_pat_hex}*) iso_report=\"$iso_report;iso_multi_present=31\" ;; *) iso_report=\"$iso_report;iso_multi_present=30\" ;; esac\n" <>
        ~S(printf '%s\n' "$iso_report")

    command = stand_in!(workspace, "iso-probe-multi", answer)

    request = %{
      command: command,
      operator_command?: false,
      args: [],
      workspace: workspace,
      read_only?: false,
      env: %{"ISO_MULTI" => "expected\nsecond line"},
      stdin: {:prompt, "iso prompt\n"},
      provider_file?: false,
      home: :disposable,
      output_limit: 65_536
    }

    assert {:ok, launch} = LocalSandbox.prepare(request)
    on_exit(fn -> LocalSandbox.cleanup(launch) end)

    port =
      Port.open({:spawn_executable, launch.executable}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        args: launch.args,
        env: launch.env,
        cd: launch.cd
      ])

    try do
      {output, status} = collect_launch(port, "", 30_000)

      assert close_launch_bounded(port, 10_000) == :ok,
             "the launch cleanup did not finish"

      assert status == 0, output
      report = parse_probe(output)
      assert report["env_checks"] == %{"ISO_MULTI" => false, "PATH" => true}
      assert output =~ ";iso_multi_present=31"
      assert report["pwd_env"] == workspace
    rescue
      e ->
        _ = close_launch_bounded(port, 10_000)
        reraise e, __STACKTRACE__
    catch
      kind, reason ->
        _ = close_launch_bounded(port, 10_000)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  # Builds the issue map for a Claude turn. `work_mode` is left out unless given.
  defp claude_issue(issue_id \\ Ecto.UUID.generate(), work_mode \\ nil) do
    issue = %{id: issue_id, title: "iso claude", description: "iso claude"}
    if work_mode, do: Map.put(issue, :work_mode, work_mode), else: issue
  end

  # Keyword options for AgentRunner.run/4 in `workspace` running `command`, merged
  # under `overrides`. The timers are long by default so that only a test that
  # sets one can lose a turn to a timer. The `command` argument is authoritative:
  # a `:config` override cannot replace the program the test asked to run.
  defp claude_opts(workspace, command, overrides) do
    defaults = [
      cwd: workspace,
      command: command,
      config: %{"command" => command},
      env: %{"ANTHROPIC_API_KEY" => "iso-synthetic-key"},
      budgeted_prompt: "iso claude prompt",
      stall_timeout: 120_000,
      max_run_ms: 120_000
    ]

    Keyword.put(Keyword.merge(defaults, overrides), :command, command)
  end

  # Starts a Claude turn delivering to `recipient_pid`, registers bounded session
  # cleanup immediately, and returns the session id.
  defp claude_start(issue, agent_id, recipient_pid, workspace, command, overrides \\ []) do
    session_id =
      AgentRunner.run(
        issue,
        agent_id,
        recipient_pid,
        claude_opts(workspace, command, overrides)
      )

    session_cleanup!(session_id)
    session_id
  end

  # Writes a stand-in program named iso-claude into `workspace`, returning its path.
  defp claude_stand_in!(workspace, body), do: stand_in!(workspace, "iso-claude", body)

  # Body of a gated stand-in: it waits at the iso-gate FIFO until released, then
  # runs `then_fragment`.
  defp claude_gate_body(then_fragment), do: gate_script("iso-ready", "iso-gate", then_fragment)

  # Records the gated turn's host identity under `target` (a session id or the
  # worker pid) by the absolute monotonic `deadline` the caller took immediately
  # before starting the turn. The capture itself proves the program and its
  # background descendant live; nothing is re-read after it returns. Returns the
  # identity map with :witness.
  defp claude_gated_identity!(target, command, workspace, deadline) do
    gated_identity!(target, command, Path.join(workspace, "iso-ready"), deadline)
  end

  # Validates the exact transcript of one session through the fixture and
  # returns its terminal message without the session id.
  defp claude_transcript!(messages, session_id) do
    case turn_terminal!(messages, session_id) do
      {:turn_completed, _session_id, result} ->
        {:turn_completed, result}

      {:turn_ended_with_error, _session_id, reason} ->
        {:turn_ended_with_error, reason}

      {:turn_ended_with_error, _session_id, reason, billed} ->
        {:turn_ended_with_error, reason, billed}
    end
  end

  describe "a Claude turn runs contained under real bubblewrap" do
    test "a successful turn hides host data, uses its scoped home and gets only its selected inputs" do
      issue_id = Ecto.UUID.generate()
      company_id = Ecto.UUID.generate()
      agent_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)
      controls = host_controls!(workspace)
      root = LocalSandbox.remembered_root()
      own_home = Path.join([root, "homes", company_id, agent_id, issue_id])
      on_exit(fn -> File.rm_rf!(Path.join([root, "homes", company_id])) end)
      refute File.exists?(own_home)

      identity_pairs = claude_identity_pairs()

      command =
        claude_stand_in!(
          workspace,
          claude_probe_answer(
            controls,
            [
              {"ANTHROPIC_API_KEY", "iso-synthetic-key"},
              {"ISO_RUN_ONLY", "run-only"} | identity_pairs
            ]
          )
        )

      # Conflicting run values for the variables the launcher owns: none may
      # reach the program, and the selected values that do must be exact.
      context = %Cympho.RuntimeContext{
        company_id: company_id,
        agent_id: agent_id,
        issue_id: issue_id,
        adapter: :claude_code,
        adapter_config: %{"command" => command},
        cwd: workspace,
        env: %{
          "ANTHROPIC_API_KEY" => "iso-synthetic-key",
          "ISO_RUN_ONLY" => "run-only",
          "HOME" => "iso-run-home",
          "TMPDIR" => "iso-run-tmp",
          "PATH" => "iso-run-path",
          "USER" => "iso-run-user",
          "LOGNAME" => "iso-run-logname",
          "XDG_CONFIG_HOME" => "iso-run-config"
        }
      }

      session_id =
        claude_start(claude_issue(issue_id), agent_id, self(), workspace, command,
          env: context.env,
          runtime_context: context,
          budgeted_prompt: "iso prompt\nsecond line"
        )

      messages = collect_session(session_id, 30_000)
      assert {:turn_completed, %{"result" => line}} = claude_transcript!(messages, session_id)

      report = parse_probe(line)

      identity_names = Enum.map(identity_pairs, &elem(&1, 0))

      assert_contained(report, controls,
        env: ~w(ANTHROPIC_API_KEY ISO_RUN_ONLY),
        values: ~w(ANTHROPIC_API_KEY ISO_RUN_ONLY) ++ identity_names,
        stdin_file?: true
      )

      assert Enum.sort(report["env"] -- ["PWD"]) ==
               Enum.sort(~w(ANTHROPIC_API_KEY HOME PATH ISO_RUN_ONLY) ++ identity_names)

      assert report["stdin"] == "iso prompt\nsecond line\n"

      assert report["argv"] == [
               "-p",
               "--bare",
               "--dangerously-skip-permissions",
               "--output-format",
               "json"
             ]

      assert report["wrote"]
      assert File.exists?(Path.join(workspace, "iso-probe-write"))
      # The home the program reported by device and inode is this run's scoped
      # home on the host, and it still exists after the turn.
      assert report["home_id"] == claude_home_id(own_home)
    end

    test "a turn without a runtime context uses a disposable home that disappears" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)
      controls = host_controls!(workspace)
      root = LocalSandbox.remembered_root()
      runs_dir = Path.join(root, "runs")
      before = Path.wildcard(Path.join(runs_dir, "run-*")) |> Enum.sort()

      identity_pairs = claude_identity_pairs()

      answer =
        claude_probe_answer(
          controls,
          [
            {"ANTHROPIC_API_KEY", "iso-synthetic-key"},
            {"ISO_RUN_ONLY", "run-only"} | identity_pairs
          ]
        )

      command = claude_stand_in!(workspace, claude_gate_body(answer))

      capture_deadline = System.monotonic_time(:millisecond) + 5_000

      session_id =
        claude_start(claude_issue(issue_id), "agent-iso", self(), workspace, command,
          env: %{"ANTHROPIC_API_KEY" => "iso-synthetic-key", "ISO_RUN_ONLY" => "run-only"},
          budgeted_prompt: "iso prompt\nsecond line"
        )

      claude_gated_identity!(session_id, command, workspace, capture_deadline)

      assert [run_dir] =
               runs_dir
               |> Path.join("run-*")
               |> Path.wildcard()
               |> MapSet.new()
               |> MapSet.difference(MapSet.new(before))
               |> MapSet.to_list()

      home_dir = Path.join(run_dir, "home")
      assert File.dir?(home_dir)
      live_home_id = claude_home_id(home_dir)

      release_gate!(Path.join(workspace, "iso-gate"))
      messages = collect_session(session_id, 30_000)
      assert {:turn_completed, %{"result" => line}} = claude_transcript!(messages, session_id)

      report = parse_probe(line)

      assert_contained(report, controls,
        env: ~w(ANTHROPIC_API_KEY ISO_RUN_ONLY),
        values: ~w(ANTHROPIC_API_KEY ISO_RUN_ONLY) ++ Enum.map(identity_pairs, &elem(&1, 0)),
        stdin_file?: true
      )

      assert report["home_id"] == live_home_id
      refute File.exists?(run_dir)
    end

    test "a provider failure answer reaches the recipient with the run's secret redacted" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)
      secret = "iso-run-secret-" <> Ecto.UUID.generate()

      body =
        ~S"""
        [ "$ISO_DEPLOY_VALUE" = "__iso_secret__" ] || exit 96
        printf 'rate limit exceeded %s done\n' "$ISO_DEPLOY_VALUE"
        """
        |> String.replace("__iso_secret__", secret)

      command = claude_stand_in!(workspace, body)

      context = %Cympho.RuntimeContext{
        issue_id: issue_id,
        agent_id: "agent-iso",
        adapter: :claude_code,
        adapter_config: %{"command" => command},
        cwd: workspace,
        env: %{"ANTHROPIC_API_KEY" => "iso-synthetic-key", "ISO_DEPLOY_VALUE" => secret},
        secret_keys: ["ISO_DEPLOY_VALUE"]
      }

      session_id =
        claude_start(claude_issue(issue_id), "agent-iso", self(), workspace, command,
          env: context.env,
          runtime_context: context,
          budgeted_prompt: "iso redaction"
        )

      messages = collect_session(session_id, 30_000)

      assert {:turn_ended_with_error, {:provider_failure, :rate_limited, snippet}} =
               claude_transcript!(messages, session_id)

      assert snippet == "rate limit exceeded [REDACTED] done"
    end

    test "a nonzero exit without output reaches the recipient as an exit-code error" do
      workspace = bound_workspace!()
      command = claude_stand_in!(workspace, "exit 3")

      session_id = claude_start(claude_issue(), "agent-iso", self(), workspace, command)
      messages = collect_session(session_id, 30_000)

      assert {:turn_ended_with_error, {:exit_code, 3}} =
               claude_transcript!(messages, session_id)
    end

    # The probe answer as one JSON result line. The report holds only hex and
    # separators, so it is safe inside the result string.
    defp claude_probe_answer(controls, env_pairs) do
      probe_script(controls, :all, env_pairs, "/usr/local/bin:/usr/bin:/bin") <>
        ~S(printf '{"type":"result","result":"%s"}\n' "$iso_report")
    end

    # The host identity pairs the launcher may pass through, when this host sets them.
    defp claude_identity_pairs do
      for name <- ~w(USER LOGNAME),
          value = System.get_env(name),
          value,
          do: {name, value}
    end

    # Device and inode of a directory on this host, asserted readable.
    defp claude_home_id(path) do
      assert {output, 0} = System.cmd("/usr/bin/stat", ["-Lc", "%d:%i", path])
      String.trim(output)
    end
  end

  describe "Plan and Ask turns cannot write the checkout and a Standard turn can" do
    test "read-only work modes refuse writes attempted in the checkout itself" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)
      token = "iso-token-" <> Ecto.UUID.generate()
      token_path = Path.join(workspace, "iso-token")
      File.write!(token_path, token <> "\n")
      command = claude_stand_in!(workspace, claude_readonly_body(token))

      for mode <- [:planning, :ask, "planning", "ask"] do
        # String modes use a string-keyed issue map, atom modes an atom-keyed
        # one, so both work-mode clauses are exercised.
        issue =
          if is_binary(mode) do
            %{
              "id" => issue_id,
              "title" => "iso claude",
              "description" => "iso claude",
              "work_mode" => mode
            }
          else
            claude_issue(issue_id, mode)
          end

        session_id = claude_start(issue, "agent-iso", self(), workspace, command)

        messages = collect_session(session_id, 30_000)

        assert {:turn_completed, %{"result" => "read=yes overwrite=no create=no"}} =
                 claude_transcript!(messages, session_id),
               "a #{inspect(mode)} turn did not report refused writes in the checkout"

        assert File.read!(token_path) == token <> "\n",
               "a #{inspect(mode)} turn overwrote the seeded token file"

        refute File.exists?(Path.join(workspace, "iso-readonly-write")),
               "a #{inspect(mode)} turn created a file in the checkout"
      end
    end

    test "a Standard turn overwrites the seeded token and creates a file in the checkout" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)
      token = "iso-token-" <> Ecto.UUID.generate()
      token_path = Path.join(workspace, "iso-token")
      File.write!(token_path, token <> "\n")
      command = claude_stand_in!(workspace, claude_readonly_body(token))

      session_id =
        claude_start(claude_issue(issue_id, :standard), "agent-iso", self(), workspace, command)

      messages = collect_session(session_id, 30_000)

      assert {:turn_completed, %{"result" => "read=yes overwrite=yes create=yes"}} =
               claude_transcript!(messages, session_id),
             "a Standard turn did not report successful writes in the checkout"

      assert File.read!(token_path) == "",
             "a Standard turn did not overwrite the seeded token file"

      assert File.exists?(Path.join(workspace, "iso-readonly-write")),
             "a Standard turn reported a create that never reached the checkout"
    end

    # The program first proves it is running in its own directory and reads
    # the seeded token from there, then tries to overwrite that token and to
    # create a new file beside it. It reports the outcomes through its answer
    # only, since a read-only checkout cannot be inspected by writing there.
    defp claude_readonly_body(token) do
      """
      [ "$(pwd -P)" = "${0%/*}" ] || exit 97
      IFS= read -r iso_token_read < iso-token || exit 97
      [ "$iso_token_read" = #{sh_quote(token)} ] || exit 97
      if ( : > iso-token ) 2>/dev/null; then iso_overwrite=yes; else iso_overwrite=no; fi
      if ( : > iso-readonly-write ) 2>/dev/null; then iso_create=yes; else iso_create=no; fi
      printf '{"type":"result","result":"read=yes overwrite=%s create=%s"}\\n' "$iso_overwrite" "$iso_create"
      """
    end
  end

  describe "a Claude turn without working bubblewrap is refused and the program never runs" do
    test "a missing bubblewrap (injected) refuses the turn before it starts" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)
      marker = Path.join(workspace, "iso-ran")
      command = claude_stand_in!(workspace, claude_refusal_body(marker))

      # Working control: the same program leaves its marker when it runs, so
      # its absence after the refusal means the program never ran.
      control_id = claude_start(claude_issue(issue_id), "agent-iso", self(), workspace, command)
      control_messages = collect_session(control_id, 30_000)

      assert {:turn_completed, %{"result" => "iso-ran"}} =
               claude_transcript!(control_messages, control_id)

      assert File.exists?(marker)
      File.rm!(marker)

      # Injected: the binary lookup always falls back to the real one, so a
      # missing bubblewrap can only be simulated. The mock stays installed
      # until the turn has been collected and the worker has exited.
      with_mock Bubblewrap, [:passthrough], binary: fn -> nil end do
        assert Bubblewrap.binary() == nil

        session_id =
          claude_start(claude_issue(issue_id), "agent-iso", self(), workspace, command)

        messages = collect_session(session_id, 30_000)
        assert_refusal_transcript!(messages, session_id, :missing)
      end

      refute File.exists?(marker)
      claude_refusal_assert_owner_error!()
    end

    test "a bubblewrap the kernel refuses stops the turn after it starts" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)
      marker = Path.join(workspace, "iso-ran")
      command = claude_stand_in!(workspace, claude_refusal_body(marker))
      copy = denied_bwrap!()

      # Working control: the same program leaves its marker when it runs, so
      # its absence after the refusal means the program never ran.
      control_id = claude_start(claude_issue(issue_id), "agent-iso", self(), workspace, command)
      control_messages = collect_session(control_id, 30_000)

      assert {:turn_completed, %{"result" => "iso-ran"}} =
               claude_transcript!(control_messages, control_id)

      assert File.exists?(marker)
      File.rm!(marker)

      Application.put_env(:cympho, :codex_bwrap_path, copy)
      assert Bubblewrap.binary() == copy

      session_id =
        claude_start(claude_issue(issue_id), "agent-iso", self(), workspace, command)

      messages = collect_session(session_id, 30_000)
      assert_refusal_transcript!(messages, session_id, :denied)
      refute File.exists?(marker)
      claude_refusal_assert_owner_error!()
    end

    # The program's first action writes its marker at the absolute checkout
    # path it was given, whatever directory it was launched from, so the
    # marker's absence can only mean the program body never started.
    defp claude_refusal_body(marker) do
      ": > " <>
        sh_quote(marker) <>
        " 2>/dev/null\n" <>
        ~S(printf '{"type":"result","result":"iso-ran"}\n')
    end

    # The owner-facing error for the refusal reason is the fixed sentence in
    # the runtime-blocked category, with no detail and no raw text carried
    # over from the failed setup.
    defp claude_refusal_assert_owner_error! do
      error =
        Cympho.Adapters.Error.normalize(:local_isolation_unavailable, adapter: "claude_code")

      assert error.message == "Local agent isolation is unavailable."
      assert error.category == :runtime_blocked
      assert is_nil(error.detail)
      assert is_nil(error.raw)
      :ok
    end
  end

  describe "cancelling a Claude turn leaves no process of the recorded host tree" do
    test "the recorded host tree is gone when the cancellation is reported and the gate was never passed" do
      workspace = bound_workspace!()

      command =
        claude_stand_in!(
          workspace,
          claude_gate_body("( : > iso-released ) 2>/dev/null")
        )

      # The long stall and run budgets leave cancellation as the only cause
      # that can end this turn.
      capture_deadline = System.monotonic_time(:millisecond) + 5_000
      session_id = claude_start(claude_issue(), "agent-iso", self(), workspace, command)

      identity = claude_gated_identity!(session_id, command, workspace, capture_deadline)

      assert :ok = AdapterSessions.cancel(session_id, :iso_cancel)

      messages = await_terminal(session_id, 30_000)

      assert gone?(identity),
             "recorded host processes outlived the cancellation: #{inspect(identity)}"

      messages = finish_session(session_id, messages, 30_000)

      assert {:turn_ended_with_error, {:cancelled, :iso_cancel}} =
               claude_transcript!(messages, session_id)

      refute File.exists?(Path.join(workspace, "iso-released"))
    end
  end

  describe "a Claude turn that times out leaves no process of the recorded host tree behind" do
    test "nothing survives when the stall timer ends a silent turn" do
      claude_timeout_assert([stall_timeout: 6_000, max_run_ms: 120_000], :stall_timeout, 6_000)
    end

    test "nothing survives when the run timer ends a silent turn" do
      claude_timeout_assert([stall_timeout: 120_000, max_run_ms: 6_000], :max_run_timeout, 6_000)
    end

    # Runs one silent gated turn whose gate is never released, so only the
    # timer under test can end it. The recorded tree, background descendant
    # included, must be gone when the terminal arrives, the terminal must not
    # arrive sooner than the configured timeout, and the fragment behind the
    # gate must never run.
    defp claude_timeout_assert(overrides, expected_reason, timeout_ms) do
      workspace = bound_workspace!()

      command =
        claude_stand_in!(workspace, claude_gate_body("( : > iso-released ) 2>/dev/null"))

      started_at = System.monotonic_time(:millisecond)
      capture_deadline = started_at + 5_000

      session_id =
        claude_start(claude_issue(), "agent-iso", self(), workspace, command, overrides)

      identity = claude_gated_identity!(session_id, command, workspace, capture_deadline)

      messages = await_terminal(session_id, 30_000)
      # Sampled on receipt, before the tree check below can take time.
      received_at = System.monotonic_time(:millisecond)

      assert gone?(identity),
             "recorded host processes outlived #{expected_reason}: #{inspect(identity)}"

      assert received_at - started_at >= timeout_ms

      messages = finish_session(session_id, messages, 30_000)

      assert {:turn_ended_with_error, ^expected_reason} =
               claude_transcript!(messages, session_id)

      refute File.exists?(Path.join(workspace, "iso-released"))
    end
  end

  describe "an output flood past the cap leaves no process of the recorded host tree" do
    test "nothing of the recorded host tree survives when the output limit is reported" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)
      flood_suffix = String.duplicate("x", 30)

      # Opens a JSON document so the turn keeps reading instead of failing on
      # the first line, then writes numbered whole lines forever once released,
      # so the retained tail can be recognised as the last lines, not any lines.
      flood =
        ~S(printf '{"result":"') <>
          "\niso_n=0\nwhile :; do iso_n=$((iso_n + 1)); printf 'iso-flood-%08d-" <>
          flood_suffix <> "\\n' \"$iso_n\"; done"

      command = claude_stand_in!(workspace, claude_gate_body(flood))

      capture_deadline = System.monotonic_time(:millisecond) + 5_000

      session_id =
        claude_start(claude_issue(issue_id), "agent-iso", self(), workspace, command,
          max_output_bytes: 16_384
        )

      identity = claude_gated_identity!(session_id, command, workspace, capture_deadline)

      release_gate!(Path.join(workspace, "iso-gate"))

      messages = await_terminal(session_id, 30_000)
      assert gone?(identity), "recorded host processes outlived the flood: #{inspect(identity)}"

      messages = finish_session(session_id, messages, 30_000)

      assert {:turn_ended_with_error, {:output_limit_exceeded, 16_384, tail}} =
               claude_transcript!(messages, session_id)

      assert byte_size(tail) in 1..8_192
      # The retained tail holds whole numbered lines and ends at a line
      # boundary, so a tail holding only a late line cannot pass.
      assert String.ends_with?(tail, "\n")

      numbers =
        for line <- tail |> String.replace_suffix("\n", "") |> String.split("\n") do
          assert [_, digits] = Regex.run(~r/\Aiso-flood-(\d{8})-#{flood_suffix}\z/, line)
          String.to_integer(digits)
        end

      assert numbers == Enum.to_list(List.first(numbers)..List.last(numbers))
      assert 300 in numbers
      refute 1 in numbers
      assert List.first(numbers) > 1
      assert List.last(numbers) >= 300
    end
  end

  describe "the death of the turn's owner leaves no process of the recorded host tree" do
    test "nothing of the recorded host tree survives when the owner is killed" do
      workspace = bound_workspace!()
      command = claude_stand_in!(workspace, claude_gate_body("( : > iso-released ) 2>/dev/null"))
      test_pid = self()
      issue = claude_issue()
      opts = claude_opts(workspace, command, [])

      # The owner starts the turn with itself as the recipient, so it is both
      # the session's controller and the turn's recipient, as the orchestrator
      # is. Killing it ends the turn through whichever owner-death path arrives
      # first; this test does not separate the two paths.
      owner =
        spawn(fn ->
          capture_deadline = System.monotonic_time(:millisecond) + 5_000
          session_id = AgentRunner.run(issue, "agent-iso", self(), opts)
          send(test_pid, {:claude_owner_session, session_id, capture_deadline})

          receive do
            :claude_owner_never -> :ok
          end
        end)

      on_exit(fn -> Process.exit(owner, :kill) end)

      assert_receive {:claude_owner_session, session_id, capture_deadline}, 10_000
      session_cleanup!(session_id)

      identity = claude_gated_identity!(session_id, command, workspace, capture_deadline)

      assert {:ok, worker} = AdapterSessions.owner(session_id)
      worker_ref = Process.monitor(worker)

      Process.exit(owner, :kill)

      assert_receive {:DOWN, ^worker_ref, :process, ^worker, :normal}, 10_000
      assert gone?(identity), "recorded host processes outlived the owner: #{inspect(identity)}"
      refute File.exists?(Path.join(workspace, "iso-released"))
    end
  end

  describe "a completed Claude turn leaves no host process behind" do
    test "the recorded host tree is gone when a turn completes while its background process runs" do
      workspace = bound_workspace!()
      answer = ~S(printf '{"type":"result","result":"iso-done"}\n')
      command = claude_stand_in!(workspace, claude_gate_body(answer))

      capture_deadline = System.monotonic_time(:millisecond) + 5_000
      session_id = claude_start(claude_issue(), "agent-iso", self(), workspace, command)
      identity = claude_gated_identity!(session_id, command, workspace, capture_deadline)

      # Releasing the gate lets the program print its answer and exit while
      # the background process it started is still running. A natural exit
      # leaves no port child for the runner's own cleanup to reap, so any
      # recorded process still alive after this point was left behind by the
      # completed turn itself.
      release_gate!(Path.join(workspace, "iso-gate"))
      messages = await_terminal(session_id, 30_000)

      assert gone?(identity),
             "recorded host processes outlived the completed turn: #{inspect(identity)}"

      messages = finish_session(session_id, messages, 30_000)

      assert {:turn_completed, %{"result" => "iso-done"}} =
               claude_transcript!(messages, session_id)
    end
  end

  describe "a Claude sign-in probe under real bubblewrap reports refused and failing answers as not signed in" do
    alias Cympho.Onboarding.Readiness.Shell

    test "a refused answer and a failing exit are quiet not-signed-in answers, against a contained ready control" do
      model = "iso-claude-model"

      root =
        tool_root!([
          {"iso-claude-ready", claude_readiness_ready_body(model)},
          {"iso-claude-refused", claude_readiness_refused_body(model)},
          {"iso-claude-failing", claude_readiness_failing_body(model)}
        ])

      missing = Path.join(root, "iso-claude-missing")
      scratch_before = claude_readiness_scratch()

      log =
        ExUnit.CaptureLog.capture_log(
          [
            level: :warning,
            metadata: [:component, :adapter, :reason],
            colors: [enabled: false],
            format: "$level $metadata$message\n"
          ],
          fn ->
            assert Shell.answers?(
                     "claude_code",
                     Path.join(root, "iso-claude-ready"),
                     model,
                     :agent
                   )

            refute Shell.answers?(
                     "claude_code",
                     Path.join(root, "iso-claude-refused"),
                     model,
                     :agent
                   )

            refute Shell.answers?(
                     "claude_code",
                     Path.join(root, "iso-claude-failing"),
                     model,
                     :agent
                   )
          end
        )

      # The ready, refused and failing answers all ran and were read: none of
      # them is a probe failure, so no onboarding warning was logged for them.
      assert Enum.filter(
               String.split(log, "\n", trim: true),
               &(&1 =~ "component=onboarding")
             ) == []

      log =
        ExUnit.CaptureLog.capture_log(
          [
            level: :warning,
            metadata: [:component, :adapter, :reason],
            colors: [enabled: false],
            format: "$level $metadata$message\n"
          ],
          fn ->
            refute Shell.answers?("claude_code", missing, model, :agent)
          end
        )

      # The missing command is refused before any launch, and that refusal is
      # the one warning the capture must show, with its reason in the metadata.
      assert [line] =
               log
               |> String.split("\n", trim: true)
               |> Enum.filter(&(&1 =~ "component=onboarding"))

      tokens = String.split(line)
      assert "adapter=claude_code" in tokens
      assert "reason=local_command_unavailable" in tokens
      assert claude_readiness_scratch() == scratch_before
    end

    # Shared containment check: inside real bubblewrap the namespace init is
    # /usr/bin/bwrap, the home is the private one, and the model the probe was
    # asked for arrived as ANTHROPIC_MODEL. Sets iso_inside to 0 otherwise.
    defp claude_readiness_check(model) do
      """
      iso_init=$({ tr '\\000' '\\n' < /proc/1/cmdline | head -n 1; } 2>/dev/null)
      iso_inside=1
      if [ "$iso_init" != /usr/bin/bwrap ] || [ "$HOME" != /home/cympho ] || [ "$ANTHROPIC_MODEL" != '#{model}' ]; then iso_inside=0; fi
      """
    end

    # Answers ready only from inside, and exits nonzero anywhere else, so a
    # launch that reaches the host, the wrong home or the wrong model cannot
    # pass the positive control.
    defp claude_readiness_ready_body(model) do
      claude_readiness_check(model) <>
        """
        if [ "$iso_inside" = 1 ]; then
          printf '%s\\n' '{"type":"result","is_error":false,"result":"ready"}'
        else
          printf '%s\\n' '{"type":"result","is_error":true,"result":"outside"}'
          exit 1
        fi
        """
    end

    # Inverted control: anywhere but inside it claims ready with exit 0, so
    # the refutation fails; inside it refuses with exit 0. Its result text is
    # the positive control's "ready", so only the error flag refuses it.
    defp claude_readiness_refused_body(model) do
      claude_readiness_check(model) <>
        """
        if [ "$iso_inside" = 1 ]; then
          printf '%s\\n' '{"type":"result","is_error":true,"result":"ready"}'
        else
          printf '%s\\n' '{"type":"result","is_error":false,"result":"ready"}'
        fi
        """
    end

    # Inverted control: anywhere but inside it claims ready with exit 0, so
    # the refutation fails; inside it prints the ready answer but exits 1, so
    # the exit status alone is the reason it does not count as signed in.
    defp claude_readiness_failing_body(model) do
      claude_readiness_check(model) <>
        """
        if [ "$iso_inside" = 1 ]; then
          printf '%s\\n' '{"type":"result","is_error":false,"result":"ready"}'
          exit 1
        else
          printf '%s\\n' '{"type":"result","is_error":false,"result":"ready"}'
        fi
        """
    end

    # Probe scratch checkouts and launcher run directories; the probe removes
    # its own, so the listing must be unchanged after the calls above.
    defp claude_readiness_scratch do
      {:ok, tmp} = Bubblewrap.realpath(System.tmp_dir!())
      checkouts = Path.wildcard(Path.join(tmp, "cympho-probe-workspace-*"))

      runs =
        case LocalSandbox.remembered_root() do
          nil -> []
          root -> Path.wildcard(Path.join(root, "runs/run-*"))
        end

      Enum.sort(checkouts ++ runs)
    end
  end

  # An issue map for a Cursor turn: a fresh id plus any extra fields an item
  # needs (for example a work mode). Returns the merged issue map.
  defp cursor_issue(extra \\ %{}),
    do:
      Map.merge(
        %{id: Ecto.UUID.generate(), title: "Cursor isolation", description: "Run."},
        extra
      )

  # Sets application config `key` to `value` until test exit, restoring the
  # previous value (or absence) on exit. Returns :ok.
  defp cursor_put_config(key, value) do
    previous = Application.fetch_env(:cympho, key)
    Application.put_env(:cympho, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:cympho, key, previous)
        :error -> Application.delete_env(:cympho, key)
      end
    end)
  end

  # Sets the host environment variable `name` to `value` until test exit,
  # restoring the previous value (or absence) on exit; a nil value deletes
  # the variable for the duration. Returns :ok.
  defp cursor_put_env(name, value) do
    previous = System.get_env(name)
    if value, do: System.put_env(name, value), else: System.delete_env(name)

    on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end

  # Writes a synthetic provider startup file into the fixture-owned host
  # HOME (the directory host_controls!/1 put in this VM's HOME) exporting
  # one harmless canary name. A launch that reads the provider file would
  # carry that name into the program, where the exact environment-name
  # checks reject it. Returns :ok.
  defp cursor_seed_provider_file! do
    File.write!(
      Path.join(System.get_env("HOME"), ".cld"),
      "export ANTHROPIC_ISO_PROVIDER_CANARY=iso-provider-canary\n"
    )
  end

  # The probe_script/4 stdin mode matching `style`: :none for :argv (the
  # probe then only reports stdin's kind), :line for :stdin.
  defp cursor_probe_stdin(:argv), do: :none
  defp cursor_probe_stdin(:stdin), do: :line

  # The {argv, stdin} a contained probe report shows for `style` when the
  # prompt is `prompt`; stdin is "" for :argv (nothing was read).
  defp cursor_expected(:argv, prompt), do: {["-p", prompt, "--output-format", "json"], ""}
  defp cursor_expected(:stdin, prompt), do: {["--cli", "--format", "json", "--quiet"], prompt}

  # Starts one Cursor turn for `issue` in `workspace` running `command` and
  # returns its session id. Options: :config (map merged over the base
  # %{command:, workspace_path:, timeout: 120_000}, so the stall timer of a
  # non-timeout item cannot end its turn), :prompt (default "iso prompt"),
  # :recipient (default the caller), :runtime_context, and :cleanup?
  # (default true: registers the fixture session cleanup at once, before
  # any receive; pass false only when the caller is not the test process,
  # as the owner-death item does, and register the cleanup in the test
  # process as soon as the session id is known there).
  defp cursor_run(issue, workspace, command, opts \\ []) do
    config =
      Map.merge(
        %{command: command, workspace_path: workspace, timeout: 120_000},
        Keyword.get(opts, :config, %{})
      )

    run_opts = [
      config: config,
      budgeted_prompt: Keyword.get(opts, :prompt, "iso prompt")
    ]

    run_opts =
      case Keyword.fetch(opts, :runtime_context) do
        {:ok, context} -> Keyword.put(run_opts, :runtime_context, context)
        :error -> run_opts
      end

    session =
      CursorAdapter.run(
        issue,
        "agent-iso",
        Keyword.get(opts, :recipient, self()),
        run_opts
      )

    if Keyword.get(opts, :cleanup?, true), do: session_cleanup!(session)
    session
  end

  # Collects one ordinary turn's messages through its terminal (the fixture
  # collect_session/2, which also waits for the worker to exit), validates
  # the started-then-progress-then-terminal shape with the fixture's
  # turn_terminal!/2, and returns {:completed, result, messages} or
  # {:error, reason, messages}. Not for the refusal item (it asserts the
  # refusal transcript itself) nor for the lifecycle items, which assert
  # gone?/1 on the line after the terminal.
  defp cursor_outcome(session, timeout_ms \\ 30_000) do
    messages = collect_session(session, timeout_ms)

    case turn_terminal!(messages, session) do
      {:turn_completed, ^session, result} -> {:completed, result, messages}
      {:turn_ended_with_error, ^session, reason} -> {:error, reason, messages}
      {:turn_ended_with_error, ^session, reason, _billed} -> {:error, reason, messages}
    end
  end

  # The sorted names in the launcher's private runs directory (empty only
  # when there is no such directory yet; any other listing failure fails
  # loudly instead of reading as an empty directory). Returns the list.
  defp cursor_run_dirs do
    case LocalSandbox.remembered_root() do
      nil ->
        []

      root ->
        runs = Path.join(root, "runs")

        case File.ls(runs) do
          {:ok, names} -> Enum.sort(names)
          {:error, :enoent} -> []
          {:error, reason} -> flunk("cannot list #{runs}: #{inspect(reason)}")
        end
    end
  end

  # Asserts the private runs listing is back to the pre-launch list `before`
  # (this launch left no run directory behind). Returns :ok.
  defp cursor_assert_runs_restored!(before) do
    after_dirs = cursor_run_dirs()

    assert after_dirs == before,
           "private run directories changed over the turn: #{inspect(before)} became #{inspect(after_dirs)}"

    :ok
  end

  # Starts a gated stand-in turn that blocks on its gate and records its
  # host tree with a live background descendant (the fixture
  # gated_identity!/4 under a capture deadline taken here, after the
  # checkout and stand-in are prepared and immediately before the turn
  # starts, so a correct timeout under test cannot fire before capture;
  # the bounded capture itself confirms the program and its live witness,
  # so no liveness is re-read here). The stand-in checks the prompt the
  # `style` way, then runs the fixture gate script with `then_fragment`
  # after release. Options: :config (merged over the cursor_run/4 base;
  # timeout items pass timeout: 6_000), :prompt. Returns
  # %{issue:, workspace:, command:, session:, identity:, runs_before:,
  # started_at:} where started_at is the launch time above.
  defp cursor_gated_start(name, style, then_fragment, opts \\ []) do
    prompt = Keyword.get(opts, :prompt, "iso prompt")
    issue = cursor_issue()
    workspace = bound_workspace!(issue.id)
    runs_before = cursor_run_dirs()

    body =
      cursor_prompt_line(style, prompt) <>
        gate_script("iso-ready", "iso-gate", then_fragment)

    command = stand_in!(workspace, name, body)
    started_at = System.monotonic_time(:millisecond)

    session =
      cursor_run(issue, workspace, command,
        config: Keyword.get(opts, :config, %{}),
        prompt: prompt
      )

    identity =
      gated_identity!(session, command, Path.join(workspace, "iso-ready"), started_at + 5_000)

    %{
      issue: issue,
      workspace: workspace,
      command: command,
      session: session,
      identity: identity,
      runs_before: runs_before,
      started_at: started_at
    }
  end

  describe "a contained Cursor turn in both launch styles" do
    for {name, style} <- [{"agent", :argv}, {"cursor", :stdin}] do
      test "#{name} (#{style} style): a contained turn gets its prompt and only the selected environment" do
        issue = cursor_issue()
        workspace = bound_workspace!(issue.id)
        controls = host_controls!(workspace)
        cursor_seed_provider_file!()
        host_key = "iso-host-cursor-key-" <> Ecto.UUID.generate()
        cursor_put_env("CURSOR_API_KEY", host_key)
        prompt = ~S(iso 'cursor' "prompt" $HOME \ end)
        runs_before = cursor_run_dirs()

        # Only the probe report comes back: its PATH value is already
        # compared inside the probe, so no raw value rides in the answer.
        answer = ~S(printf '{"result":"%s"}\n' "$iso_report")

        probe =
          probe_script(
            controls,
            cursor_probe_stdin(unquote(style)),
            [
              {"CURSOR_API_KEY", host_key},
              {"ISO_RUN_ONLY", "run-only"},
              {"TERM", "dumb"}
            ],
            "/usr/local/bin:/usr/bin:/bin"
          )

        command = stand_in!(workspace, unquote(name), probe <> answer)

        session =
          cursor_run(issue, workspace, command,
            prompt: prompt,
            config: %{
              env: %{
                "ISO_RUN_ONLY" => "run-only",
                "ISO_EMPTY" => "",
                "HOME" => "/iso-evil-home",
                "PATH" => "/iso-evil-path",
                "TMPDIR" => "/iso-evil-tmp",
                "XDG_CONFIG_HOME" => "/iso-evil-xdg"
              }
            }
          )

        assert {:completed, %{"result" => result}, _messages} = cursor_outcome(session)

        report = parse_probe(result)

        # The probe also checks the synthetic cookie and the other tenant's
        # sentinel under $HOME itself, and assert_contained/3 checks the one
        # exec-time PWD equals the bound checkout. The runtime HOME, PATH,
        # TMPDIR and XDG overrides and the empty value never reach the
        # program; the exact name list and PATH value below pin that down.
        # Both styles deliver the prompt without a regular file on stdin:
        # :argv puts it in argv and reads no stdin, :stdin sends it through
        # the port, so stdin must be observed and not a regular file. The
        # seeded provider file's canary name is in neither list, so a launch
        # that read that file would be rejected by the exact-name checks.
        assert_contained(report, controls,
          env: ~w(CURSOR_API_KEY ISO_RUN_ONLY TERM),
          values: ~w(CURSOR_API_KEY ISO_RUN_ONLY TERM),
          stdin_file?: false
        )

        identity_names = for var <- ~w(USER LOGNAME), System.get_env(var), do: var

        assert Enum.sort(report["env"] -- ["PWD"]) ==
                 Enum.sort(~w(CURSOR_API_KEY HOME PATH ISO_RUN_ONLY TERM) ++ identity_names)

        {argv, stdin} = cursor_expected(unquote(style), prompt)
        assert report["argv"] == argv
        assert report["stdin"] == stdin
        if unquote(style) == :stdin, do: assert(report["stdin_line_complete"] == true)
        assert report["wrote"]
        assert File.exists?(Path.join(workspace, "iso-probe-write"))
        cursor_assert_runs_restored!(runs_before)
      end

      test "#{name} (#{style} style): a provider failure is redacted and a failing status is relayed" do
        issue = cursor_issue()
        workspace = bound_workspace!(issue.id)
        host_key = "iso-host-cursor-key-" <> Ecto.UUID.generate()
        run_secret = "iso-run-secret-" <> Ecto.UUID.generate()
        cursor_put_env("CURSOR_API_KEY", host_key)

        # The redaction list also holds fallback host credentials (the
        # application anthropic/openclaw/openai keys and OPENAI_API_KEY);
        # isolate each of those sources so an unrelated inherited value,
        # however short, cannot rewrite the expected sentence. The run
        # secret's name matches no credential-name pattern, so its
        # redaction comes only through the run's declared secret keys.
        cursor_put_env("OPENAI_API_KEY", nil)
        cursor_put_config(:anthropic_api_key, nil)
        cursor_put_config(:openclaw_api_key, nil)
        cursor_put_config(:openai_api_key, nil)
        runs_before = cursor_run_dirs()

        context = %Cympho.RuntimeContext{
          issue_id: issue.id,
          agent_id: "agent-iso",
          adapter: :cursor,
          adapter_config: %{},
          cwd: workspace,
          env: %{"ISO_DEPLOY_VALUE" => run_secret},
          secret_keys: ["ISO_DEPLOY_VALUE"]
        }

        run_opts = [
          runtime_context: context,
          config: %{env: %{"ISO_DEPLOY_VALUE" => run_secret}}
        ]

        # Each selected value must be the program's own: a mismatch exits 96
        # instead of printing the failure line, so the two redacted marks
        # cannot both stand for one delivered value.
        value_check =
          "[ \"$CURSOR_API_KEY\" = #{sh_quote(host_key)} ] && " <>
            "[ \"$ISO_DEPLOY_VALUE\" = #{sh_quote(run_secret)} ] || exit 96\n"

        prompt_check = cursor_prompt_line(unquote(style))

        failure =
          ~S(printf '%s\n' "rate limit exceeded for key $CURSOR_API_KEY and $ISO_DEPLOY_VALUE")

        stand_in!(workspace, unquote(name), prompt_check <> value_check <> failure)

        session =
          cursor_run(issue, workspace, Path.join(workspace, unquote(name)), run_opts)

        assert {:error, {:provider_failure, :rate_limited, snippet}, _messages} =
                 cursor_outcome(session)

        assert snippet == "rate limit exceeded for key [REDACTED] and [REDACTED]"
        cursor_assert_runs_restored!(runs_before)

        failing = "printf 'ordinary iso failure\\n'\nexit 3"
        stand_in!(workspace, unquote(name), prompt_check <> value_check <> failing)

        session =
          cursor_run(issue, workspace, Path.join(workspace, unquote(name)), run_opts)

        assert {:error, {:exit_code, 3}, _messages} = cursor_outcome(session)
        cursor_assert_runs_restored!(runs_before)
      end
    end
  end

  describe "the Cursor checkout refuses writes in Plan and Ask and accepts them in Standard" do
    for {name, style} <- [{"agent", :argv}, {"cursor", :stdin}] do
      test "#{name} (#{style} style): Plan and Ask cannot write the checkout and Standard can" do
        for {extra, writable?} <- [
              {%{}, true},
              {%{work_mode: :standard}, true},
              {%{work_mode: :planning}, false},
              {%{work_mode: :ask}, false},
              {%{"work_mode" => "ask"}, false}
            ] do
          issue = cursor_issue(extra)
          workspace = bound_workspace!(issue.id)
          keep = Path.join(workspace, "iso-readonly-keep")
          token = "iso-readonly-token-" <> Ecto.UUID.generate()
          File.write!(keep, token)

          command =
            stand_in!(workspace, unquote(name), cursor_readonly_body(unquote(style), token))

          session = cursor_run(issue, workspace, command)

          assert {:completed, %{"result" => result, "pwd" => pwd}, _messages} =
                   cursor_outcome(session)

          expected = if writable?, do: "wrote-wrote", else: "kept-kept"

          assert {result, pwd} == {expected, workspace},
                 "work mode #{inspect(extra)}"

          assert File.exists?(Path.join(workspace, "iso-readonly-new")) == writable?,
                 "work mode #{inspect(extra)}"

          assert File.read!(keep) == if(writable?, do: "changed", else: token),
                 "work mode #{inspect(extra)}"
        end
      end
    end

    # Reports only through its answer: it first reads the seeded token from
    # the pre-existing file (exiting 96 if that file is not visible with
    # `token` in it), then tries to create one file and to truncate the
    # existing one in its working directory, each in a subshell so a failed
    # redirection does not end the program before it can answer.
    defp cursor_readonly_body(style, token) do
      cursor_prompt_line(style) <>
        "[ \"$(cat iso-readonly-keep)\" = #{sh_quote(token)} ] || exit 96\n" <>
        ~S"""
        if ( : > iso-readonly-new ) 2>/dev/null; then iso_readonly_new=wrote; else iso_readonly_new=kept; fi
        if ( printf changed > iso-readonly-keep ) 2>/dev/null; then iso_readonly_old=wrote; else iso_readonly_old=kept; fi
        printf '{"result":"%s-%s","pwd":"%s"}\n' "$iso_readonly_new" "$iso_readonly_old" "$(pwd -P)"
        """
    end
  end

  describe "a Cursor turn is refused when bubblewrap is missing or unusable" do
    for {name, style} <- [{"agent", :argv}, {"cursor", :stdin}] do
      test "#{name} (#{style} style): missing bubblewrap is refused and the program does not run" do
        issue = cursor_issue()
        workspace = bound_workspace!(issue.id)
        marker = Path.join(workspace, "iso-ran")

        # The stand-in's first action writes this marker at its absolute
        # checkout path. One ordinary run with working bubblewrap proves
        # the marker appears from that absolute path; it is then removed,
        # so its absence after the refusal shows the program did not run.
        command =
          stand_in!(
            workspace,
            unquote(name),
            "printf ran > #{sh_quote(marker)}\nprintf '{\"result\":\"ran\"}\\n'"
          )

        session = cursor_run(issue, workspace, command)
        assert {:completed, %{"result" => "ran"}, _messages} = cursor_outcome(session)
        assert File.exists?(marker)
        File.rm!(marker)
        runs_before = cursor_run_dirs()

        # Injected: on the runner the real bubblewrap is always found, so a
        # mock makes the lookup return nil. The mock stays installed until
        # the worker exits.
        with_mock Bubblewrap, [:passthrough], binary: fn -> nil end do
          assert Bubblewrap.binary() == nil
          session = cursor_run(issue, workspace, command)
          messages = collect_session(session, 30_000)
          assert_refusal_transcript!(messages, session, :missing)
          cursor_refusal_assert_refused!(workspace, runs_before)
        end
      end

      test "#{name} (#{style} style): a kernel-refused bubblewrap ends in the fixed refusal and the program does not run" do
        issue = cursor_issue()
        workspace = bound_workspace!(issue.id)
        marker = Path.join(workspace, "iso-ran")

        # Same stand-in and marker as the missing case: the ordinary run
        # proves the marker appears at the absolute checkout path, then
        # the marker is removed before the refused launch.
        command =
          stand_in!(
            workspace,
            unquote(name),
            "printf ran > #{sh_quote(marker)}\nprintf '{\"result\":\"ran\"}\\n'"
          )

        session = cursor_run(issue, workspace, command)
        assert {:completed, %{"result" => "ran"}, _messages} = cursor_outcome(session)
        assert File.exists?(marker)
        File.rm!(marker)
        runs_before = cursor_run_dirs()

        denied = denied_bwrap!()
        cursor_put_config(:codex_bwrap_path, denied)
        assert Bubblewrap.binary() == denied

        session = cursor_run(issue, workspace, command)
        messages = collect_session(session, 30_000)
        assert_refusal_transcript!(messages, session, :denied)
        cursor_refusal_assert_refused!(workspace, runs_before)
      end
    end

    # Asserts the owner-facing rendering of the refusal is the fixed
    # sentence with no raw setup output attached, that the stand-in never
    # ran (its marker is absent from the checkout), and that no private
    # run directory was left behind.
    defp cursor_refusal_assert_refused!(workspace, runs_before) do
      error =
        Cympho.Adapters.Error.normalize(:local_isolation_unavailable, adapter: "cursor")

      assert error.message == "Local agent isolation is unavailable."
      assert error.raw == nil
      assert error.detail == nil
      refute File.exists?(Path.join(workspace, "iso-ran"))
      cursor_assert_runs_restored!(runs_before)
    end
  end

  describe "cancelling a Cursor turn in both launch styles leaves no recorded process" do
    for {name, style} <- [{"agent", :argv}, {"cursor", :stdin}] do
      test "#{name} (#{style} style): cancel leaves no process of the recorded host tree" do
        # The gated stand-in is never released: only the cancel can end it.
        # cursor_gated_start has already recorded the live host tree (with
        # its background descendant) and registered the bounded session
        # cleanup, before this test makes any assertion of its own.
        %{session: session, identity: identity, runs_before: runs_before} =
          cursor_gated_start(unquote(name), unquote(style), "exit 0")

        assert AdapterSessions.cancel(session, :iso_cancel) == :ok

        messages = await_terminal(session, 30_000)
        # No wait between the terminal message and this check: the adapter
        # closes the port tree and removes the run directory before it
        # sends the terminal, so everything recorded must already be gone.
        assert gone?(identity),
               "recorded host processes outlived the cancel: #{inspect(identity)}"

        messages = finish_session(session, messages, 30_000)

        assert turn_terminal!(messages, session) ==
                 {:turn_ended_with_error, session, {:cancelled, :iso_cancel}}

        cursor_assert_runs_restored!(runs_before)
      end
    end
  end

  describe "a stall timeout and the run deadline leave no process behind" do
    # The gated stand-in is never released: the timer under test must end it.
    # Identity is captured within 5 s of launch (cursor_gated_start), before
    # the 6 s timer under test can fire, and the recorded tree, background
    # descendant included, is checked gone on the line after the terminal.
    for {name, style} <- [{"agent", :argv}, {"cursor", :stdin}] do
      test "#{name} (#{style} style): a stall timeout leaves no process of the recorded host tree" do
        %{
          session: session,
          identity: identity,
          runs_before: runs_before,
          started_at: started_at
        } =
          cursor_gated_start(unquote(name), unquote(style), "exit 0", config: %{timeout: 6_000})

        messages = await_terminal(session, 30_000)
        terminal_at = System.monotonic_time(:millisecond)

        assert gone?(identity),
               "recorded host processes outlived the stall timeout: #{inspect(identity)}"

        assert terminal_at - started_at >= 6_000
        messages = finish_session(session, messages, 30_000)
        assert turn_terminal!(messages, session) == {:turn_ended_with_error, session, :timeout}
        cursor_assert_runs_restored!(runs_before)
      end

      test "#{name} (#{style} style): the run deadline leaves no process of the recorded host tree" do
        cursor_put_config(:adapter_max_run_ms, 6_000)

        %{
          session: session,
          identity: identity,
          runs_before: runs_before,
          started_at: started_at
        } =
          cursor_gated_start(unquote(name), unquote(style), "exit 0", config: %{timeout: 120_000})

        messages = await_terminal(session, 30_000)
        terminal_at = System.monotonic_time(:millisecond)

        assert gone?(identity),
               "recorded host processes outlived the run deadline: #{inspect(identity)}"

        assert terminal_at - started_at >= 6_000
        messages = finish_session(session, messages, 30_000)

        assert turn_terminal!(messages, session) ==
                 {:turn_ended_with_error, session, :max_run_timeout}

        cursor_assert_runs_restored!(runs_before)
      end
    end
  end

  describe "a Cursor output flood past the cap leaves no recorded process" do
    for {name, style} <- [{"agent", :argv}, {"cursor", :stdin}] do
      test "#{name} (#{style} style): a flood past the cap ends the turn and leaves no recorded process" do
        # Numbered lines: the tail must hold a late consecutive run (and
        # not the first line), which shows the cap was crossed well past
        # its start rather than tripped early.
        fragment = """
        iso_flood_n=0
        while :; do iso_flood_n=$((iso_flood_n + 1)); printf 'iso-flood-line-%s-xxxxxxxxxxxxxxxxxxxxxxxx\\n' "$iso_flood_n"; done
        """

        # The gated start records the host tree (program and background
        # descendant) while it is still blocked at the gate, so no flood
        # output exists yet and the stall timer keeps its long budget. The
        # flood loop runs only after the gate is released, and the gate
        # script leaves the pipe signal ignored throughout.
        %{
          workspace: workspace,
          session: session,
          identity: identity,
          runs_before: runs_before
        } =
          cursor_gated_start(unquote(name), unquote(style), fragment,
            config: %{max_output_bytes: 16_384}
          )

        release_gate!(Path.join(workspace, "iso-gate"))

        messages = await_terminal(session, 30_000)

        assert gone?(identity),
               "recorded host processes outlived the flood: #{inspect(identity)}"

        messages = finish_session(session, messages, 30_000)

        assert {:turn_ended_with_error, ^session, {:output_limit_exceeded, 16_384, tail}} =
                 turn_terminal!(messages, session)

        cursor_assert_runs_restored!(runs_before)

        assert byte_size(tail) in 1..8_192
        assert String.ends_with?(tail, "\n")

        numbers =
          for line <- tail |> String.replace_suffix("\n", "") |> String.split("\n") do
            assert [_, number] = Regex.run(~r/^iso-flood-line-(\d+)-x{24}$/, line)
            String.to_integer(number)
          end

        assert numbers != []
        assert hd(numbers) > 1
        assert 300 in numbers
        assert numbers == Enum.to_list(hd(numbers)..List.last(numbers))
      end
    end
  end

  describe "the death of a Cursor turn's owner in both launch styles" do
    for {name, style} <- [{"agent", :argv}, {"cursor", :stdin}] do
      test "#{name} (#{style} style): the owner's death leaves no process of the recorded tree" do
        issue = cursor_issue()
        workspace = bound_workspace!(issue.id)
        runs_before = cursor_run_dirs()

        body =
          cursor_prompt_line(unquote(style)) <>
            gate_script("iso-ready", "iso-gate", "exit 0")

        command = stand_in!(workspace, unquote(name), body)
        test_pid = self()

        # The owner is both the controller that starts the turn and the
        # recipient of its messages, as an orchestrator is. It parks until
        # killed; the on_exit kill is only a fallback for a failed test.
        # The capture deadline is taken inside the owner, immediately
        # before it starts the turn.
        owner =
          spawn(fn ->
            deadline = System.monotonic_time(:millisecond) + 5_000

            session =
              cursor_run(issue, workspace, command, recipient: self(), cleanup?: false)

            send(test_pid, {:cursor_owner_death_session, session, deadline})

            receive do
              :cursor_owner_death_never -> :ok
            end
          end)

        on_exit(fn -> Process.exit(owner, :kill) end)
        assert_receive {:cursor_owner_death_session, session, deadline}, 10_000
        session_cleanup!(session)

        identity =
          gated_identity!(session, command, Path.join(workspace, "iso-ready"), deadline)

        assert {:ok, worker} = AdapterSessions.owner(session)
        ref = Process.monitor(worker)

        Process.exit(owner, :kill)
        assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 10_000
        assert gone?(identity), "recorded host processes outlived the owner: #{inspect(identity)}"
        cursor_assert_runs_restored!(runs_before)
      end
    end
  end

  describe "a finished Cursor turn with a background descendant leaves no process of its recorded host tree" do
    for {name, style} <- [{"agent", :argv}, {"cursor", :stdin}] do
      test "#{name} (#{style} style): completion leaves no process of the recorded host tree" do
        # The gated start records the host tree with a live background
        # descendant in it and registers the bounded session cleanup.
        %{
          workspace: workspace,
          session: session,
          identity: identity,
          runs_before: runs_before
        } =
          cursor_gated_start(
            unquote(name),
            unquote(style),
            ~S(printf '{"result":"iso-done"}\n')
          )

        release_gate!(Path.join(workspace, "iso-gate"))

        messages = await_terminal(session, 30_000)

        assert gone?(identity),
               "recorded host processes outlived the completed turn: #{inspect(identity)}"

        messages = finish_session(session, messages, 30_000)

        assert {:turn_completed, ^session, %{"result" => "iso-done"}} =
                 turn_terminal!(messages, session)

        cursor_assert_runs_restored!(runs_before)
      end
    end
  end

  describe "a bare Cursor command resolved from the test tool root" do
    for {name, style} <- [{"agent", :argv}, {"cursor", :stdin}] do
      test "#{name} (#{style} style): when host lookup misses, the bare command runs from the mounted tool root" do
        issue = cursor_issue()
        workspace = bound_workspace!(issue.id)
        controls = host_controls!(workspace)
        cursor_seed_provider_file!()
        host_key = "iso-host-cursor-key-" <> Ecto.UUID.generate()
        cursor_put_env("CURSOR_API_KEY", host_key)
        # The host finder must not pick a real binary: with it returning nil
        # the adapter hands the bare name to the launcher, which can only
        # resolve it on the sandbox PATH built from the tool root.
        cursor_put_config(:cursor_executable_finder, fn _name -> nil end)
        prompt = "iso prompt"
        root = tool_root!()
        runs_before = cursor_run_dirs()

        # The executable path is compared inside the stand-in against the
        # shell-quoted expected path and never rides in the JSON answer, so
        # a path holding a quote or a backslash cannot break the answer;
        # only a mismatch (exit 96 below) fails the turn. The probe report
        # alone comes back, and it already checks the exact PATH value.
        self_check = "[ \"$0\" = #{sh_quote(Path.join(root, unquote(name)))} ] || exit 96\n"
        answer = ~S(printf '{"result":"%s"}\n' "$iso_report")

        probe =
          probe_script(
            controls,
            cursor_probe_stdin(unquote(style)),
            [
              {"CURSOR_API_KEY", host_key},
              {"TERM", "dumb"}
            ],
            "#{root}:/usr/local/bin:/usr/bin:/bin"
          )

        stand_in!(root, unquote(name), self_check <> probe <> answer)

        session =
          cursor_run(issue, workspace, unquote(name),
            prompt: prompt,
            config: %{env: %{"PATH" => "/iso-evil-path"}}
          )

        assert {:completed, %{"result" => result}, _messages} = cursor_outcome(session)

        report = parse_probe(result)

        assert_contained(report, controls,
          env: ~w(CURSOR_API_KEY TERM),
          values: ~w(CURSOR_API_KEY TERM),
          stdin_file?: false
        )

        identity_names = for var <- ~w(USER LOGNAME), System.get_env(var), do: var

        assert Enum.sort(report["env"] -- ["PWD"]) ==
                 Enum.sort(~w(CURSOR_API_KEY HOME PATH TERM) ++ identity_names)

        {argv, stdin} = cursor_expected(unquote(style), prompt)
        assert report["argv"] == argv
        assert report["stdin"] == stdin
        if unquote(style) == :stdin, do: assert(report["stdin_line_complete"] == true)
        assert report["wrote"]
        assert File.exists?(Path.join(workspace, "iso-probe-write"))
        cursor_assert_runs_restored!(runs_before)
      end
    end
  end

  # Stand-in program name for a prompt route. Takes a route atom (:stdin,
  # :argv or :codex) and returns the bare program name carried by the tool
  # root: the preset program is named codex, the plain routes iso-agent.
  defp process_name(:codex), do: "codex"
  defp process_name(_subject), do: "iso-agent"

  # Adapter config for a route. Takes a route atom and a stall timeout in
  # milliseconds (a whole number of seconds, which the preset takes as
  # timeout_sec) and returns the config map for ProcessAdapter.run/4.
  defp process_config(:stdin, timeout_ms) do
    %{"command" => process_name(:stdin), "timeout" => timeout_ms}
  end

  defp process_config(:argv, timeout_ms) do
    %{
      "command" => process_name(:argv),
      "timeout" => timeout_ms,
      "prompt_stdin" => false,
      "prompt_arg_template" => ["--prompt", "{{prompt}}"]
    }
  end

  defp process_config(:codex, timeout_ms) do
    "process-codex"
    |> Cympho.RuntimeProfiles.config()
    |> Map.put("timeout_sec", div(timeout_ms, 1_000))
  end

  # Plain issue map for a turn. Takes the issue id (the bound checkout is
  # workspace_path(id)) and a work mode, and returns the issue map the
  # adapter reads its prompt, environment and read-only mount from.
  defp process_issue(id, work_mode \\ :standard) do
    %{
      id: id,
      title: "Process isolation check",
      description: "iso process isolation check",
      status: :todo,
      priority: :medium,
      work_mode: work_mode
    }
  end

  # Tool root holding one stand-in program. Takes a route atom and the
  # program body, registers the tool root, and returns {root, program_path}.
  defp process_program(subject, body) do
    name = process_name(subject)
    root = tool_root!([{name, body}])
    {root, Path.join(root, name)}
  end

  # Tool root holding a gated stand-in. Takes a route atom and the shell
  # fragment that runs after the gate opens, and returns {root, program_path}
  # for a program built on gate_script("iso-ready", "iso-gate", fragment);
  # the gate is released with release_gate!(Path.join(workspace, "iso-gate")).
  defp process_gated_program(subject, then_fragment) do
    process_program(subject, gate_script("iso-ready", "iso-gate", then_fragment))
  end

  # Starts one turn. Takes a route atom, an issue map from process_issue/2
  # and the bound workspace, plus options: :prompt (default "iso prompt"),
  # :timeout_ms stall timeout (default 120_000, so a timeout under test in
  # another item is the only one that can fire), :recipient (default the
  # test process), :extra_opts (more run options such as max_output_bytes),
  # and, when a runtime context is wanted, :env (the run environment map,
  # also carried by the context) with optional :secret_keys naming its
  # secret values. Registers bounded session cleanup at once unless
  # register_cleanup: false is given (for a turn started by a spawned
  # owner process, which registers its own cleanup from the test process).
  # Returns the session id.
  defp process_start(subject, issue, workspace, opts \\ []) do
    prompt = Keyword.get(opts, :prompt, "iso prompt")
    timeout_ms = Keyword.get(opts, :timeout_ms, 120_000)
    recipient = Keyword.get(opts, :recipient, self())

    run_opts =
      [
        cwd: workspace,
        budgeted_prompt: prompt,
        config: process_config(subject, timeout_ms)
      ] ++ Keyword.get(opts, :extra_opts, [])

    run_opts =
      case Keyword.fetch(opts, :env) do
        {:ok, env} ->
          context = %Cympho.RuntimeContext{
            issue_id: issue.id,
            agent_id: "agent-iso",
            adapter: :process,
            adapter_config: %{},
            cwd: workspace,
            env: env,
            secret_keys: Keyword.get(opts, :secret_keys, [])
          }

          run_opts ++ [env: env, runtime_context: context]

        :error ->
          run_opts
      end

    session_id = ProcessAdapter.run(issue, "agent-iso", recipient, run_opts)
    if Keyword.get(opts, :register_cleanup, true), do: session_cleanup!(session_id)
    session_id
  end

  # Captures the recorded host tree of a gated program. Takes a session id,
  # the program path, the bound workspace and the capture deadline the
  # caller recorded immediately before starting the turn; waits for the
  # ready marker and the live background witness inside that deadline and
  # returns the identity map gated_identity!/4 returns.
  defp process_gate_identity(session_id, program, workspace, deadline) do
    gated_identity!(session_id, program, Path.join(workspace, "iso-ready"), deadline)
  end

  # Returns the result map of a completed turn. Takes the messages for a
  # session and the session id, validates the transcript with the fixture's
  # turn_terminal!/2, and asserts the terminal message is a completion
  # carrying the result.
  defp process_result!(messages, session_id) do
    assert {:turn_completed, ^session_id, result} = turn_terminal!(messages, session_id)
    result
  end

  describe "a contained process turn gets only its prompt and selected environment" do
    for {subject, index} <- Enum.with_index([:stdin, :argv, :codex]) do
      test "#{subject}: the turn runs contained, carries its prompt by one route and selects its environment" do
        subject = Enum.at([:stdin, :argv, :codex], unquote(index))
        id = Ecto.UUID.generate()
        workspace = bound_workspace!(id)
        controls = host_controls!(workspace)
        # The failure-shape output carries this value, which the explicit
        # secret selection must redact; its name matches no credential-name
        # heuristic, so only the explicit selection can redact it.
        secret = "iso-run-value-" <> Ecto.UUID.generate()
        prompt = "iso prompt: it's $HOME `id`\nsecond line"
        issue = process_issue(id)

        # Where the prompt arrives for this route, and nothing else: the
        # prompt file on stdin for the plain and preset routes (their
        # prompt_stdin is unset, so the prompt goes through the prompt
        # file), argv only for the argv route (stdin then is the port, not
        # a file, and reports its kind, not its bytes). The preset model is
        # read from the preset itself, so a preset change does not fail
        # this routing check.
        {stdin_mode, expected_stdin, expected_argv, stdin_file?} =
          case subject do
            :stdin ->
              {:all, prompt <> "\n", [], true}

            :argv ->
              {:none, "", ["--prompt", prompt], false}

            :codex ->
              {:all, prompt <> "\n",
               ~w(exec --sandbox workspace-write --skip-git-repo-check --color never --json) ++
                 ["--model", process_config(:codex, 120_000)["model"]], true}
          end

        # Identity forwarding is checked against synthetic host values set
        # for this test, so the check runs whether or not the invoking
        # environment carries USER and LOGNAME, and never trips over a
        # value holding a newline.
        previous_identity = Map.new(~w(USER LOGNAME), &{&1, System.get_env(&1)})

        on_exit(fn ->
          for {name, value} <- previous_identity do
            if value, do: System.put_env(name, value), else: System.delete_env(name)
          end
        end)

        System.put_env("USER", "iso-user")
        System.put_env("LOGNAME", "iso-log")

        identity_pairs = [{"USER", "iso-user"}, {"LOGNAME", "iso-log"}]
        identity_names = Enum.map(identity_pairs, &elem(&1, 0))

        # A provider-prefixed canary sits in a file under the synthetic host
        # home this test replaced HOME with. Process asks for no provider
        # file, so sourcing that file (and forwarding the canary) would put
        # the canary name inside; the exact environment-name check below
        # then fails. The canary is never put in the run environment.
        File.write!(
          Path.join(System.get_env("HOME"), ".cld"),
          "ANTHROPIC_ISO_CANARY=iso-provider-" <> Ecto.UUID.generate() <> "\n"
        )

        # The run environment carries values the launch must drop or replace:
        # an empty value, CYMPHO_PROMPT_FILE (which Process drops itself),
        # and HOME, PATH, TMPDIR and XDG_* under wrong names.
        run_env = %{
          "ISO_RUN_ONLY" => "run-only",
          "ISO_RUN_VALUE" => secret,
          "ISO_EMPTY" => "",
          "CYMPHO_PROMPT_FILE" => "iso-prompt-file-value",
          "HOME" => "/iso-not-home",
          "PATH" => "/iso-not-path",
          "TMPDIR" => "/iso-not-tmp",
          "XDG_CONFIG_HOME" => "/iso-not-xdg"
        }

        # The same program first answers with the probe report, then shows
        # each failure shape: a provider failure naming the selected run
        # value, and a plain exit status with no output.
        modes = ~S"""
        case "${ISO_MODE-}" in
          fail) printf 'rate limit exceeded %s\n' "$ISO_RUN_VALUE"; exit 0 ;;
          status) exit 7 ;;
        esac
        """

        start = fn env ->
          process_start(subject, issue, workspace,
            env: env,
            prompt: prompt,
            secret_keys: ["ISO_RUN_VALUE"]
          )
        end

        root = tool_root!([])
        expected_path = root <> ":/usr/local/bin:/usr/bin:/bin"

        env_pairs =
          [
            {"HOME", "/home/cympho"},
            {"ISO_RUN_ONLY", "run-only"},
            {"ISO_RUN_VALUE", secret},
            {"ISSUE_ID", id},
            {"AGENT_ID", "agent-iso"}
          ] ++ identity_pairs

        body =
          modes <>
            probe_script(controls, stdin_mode, env_pairs, expected_path) <>
            process_answer(subject, ~S("$iso_report"))

        stand_in!(root, process_name(subject), body)

        session_id = start.(run_env)
        messages = collect_session(session_id, 30_000)
        result = process_result!(messages, session_id)

        if subject == :codex do
          assert result["usage"] == %{
                   "input_tokens" => 3,
                   "cached_input_tokens" => 0,
                   "output_tokens" => 2
                 }
        end

        assert is_binary(result["result"])
        report = parse_probe(result["result"])
        run_names = ~w(AGENT_ID ISSUE_ID ISSUE_PAYLOAD ISO_RUN_ONLY ISO_RUN_VALUE)

        assert_contained(report, controls,
          env: run_names,
          values: Enum.map(env_pairs, &elem(&1, 0)),
          stdin_file?: stdin_file?
        )

        assert Enum.sort(report["env"] -- ["PWD"]) ==
                 Enum.sort(~w(HOME PATH) ++ run_names ++ identity_names)

        assert report["stdin"] == expected_stdin
        assert report["argv"] == expected_argv
        assert report["wrote"]
        assert File.exists?(Path.join(workspace, "iso-probe-write"))

        # The redaction list also holds fallback host and application
        # credentials; isolate those sources for the failure case below so
        # an unrelated inherited value, however short, cannot rewrite the
        # expected sentence. The run value's name matches no
        # credential-name pattern, so its redaction comes only through the
        # explicit selection. Prior values are restored on test exit.
        previous_fallback_config =
          Map.new(
            [:anthropic_api_key, :openclaw_api_key, :openai_api_key],
            &{&1, Application.fetch_env(:cympho, &1)}
          )

        previous_fallback_env =
          Map.new(~w(OPENAI_API_KEY CURSOR_API_KEY), &{&1, System.get_env(&1)})

        on_exit(fn ->
          for {key, value} <- previous_fallback_config do
            case value do
              {:ok, value} -> Application.put_env(:cympho, key, value)
              :error -> Application.delete_env(:cympho, key)
            end
          end

          for {name, value} <- previous_fallback_env do
            if value, do: System.put_env(name, value), else: System.delete_env(name)
          end
        end)

        for key <- [:anthropic_api_key, :openclaw_api_key, :openai_api_key],
            do: Application.delete_env(:cympho, key)

        for name <- ~w(OPENAI_API_KEY CURSOR_API_KEY), do: System.delete_env(name)

        session_id = start.(Map.put(run_env, "ISO_MODE", "fail"))
        messages = collect_session(session_id, 30_000)

        assert {:turn_ended_with_error, ^session_id, {:provider_failure, :rate_limited, snippet}} =
                 turn_terminal!(messages, session_id)

        assert snippet == "rate limit exceeded [REDACTED]"

        session_id = start.(Map.put(run_env, "ISO_MODE", "status"))
        messages = collect_session(session_id, 30_000)

        assert {:turn_ended_with_error, ^session_id, {:exit_code, 7, ""}} =
                 turn_terminal!(messages, session_id)
      end
    end
  end

  describe "planning and ask turns cannot write the checkout, a standard turn can" do
    for {subject, index} <- Enum.with_index([:stdin, :argv, :codex]) do
      test "#{subject}: a write in the bound checkout fails for planning and ask and lands for standard" do
        subject = Enum.at([:stdin, :argv, :codex], unquote(index))
        id = Ecto.UUID.generate()
        workspace = bound_workspace!(id)
        marker = Path.join(workspace, "iso-mode-write")
        seed = Path.join(workspace, "iso-seed")
        seed_value = "iso-seed-" <> Ecto.UUID.generate()
        File.write!(seed, seed_value <> "\n")

        # The checkout may be read-only, so the program reports only through
        # its answer; the host files show whether its writes landed. It first
        # reads the seeded file from its cwd (so a different directory
        # mounted at the checkout path reports a different text), then tries
        # to overwrite the seeded file and to create a new one.
        body =
          ~S"""
          iso_seed=$(cat iso-seed 2>/dev/null)
          if ( printf 'bad\n' > iso-seed ) 2>/dev/null; then iso_o=1; else iso_o=0; fi
          if ( : > iso-mode-write ) 2>/dev/null; then iso_w=1; else iso_w=0; fi
          iso_text="seed=$iso_seed create=$iso_w overwrite=$iso_o pwd=$(pwd -P)"
          """ <> process_answer(subject, ~S("$iso_text"))

        {_root, _program} = process_program(subject, body)

        for {mode, wrote} <- [planning: 0, ask: 0, standard: 1] do
          issue = process_issue(id, mode)
          session_id = process_start(subject, issue, workspace)
          messages = collect_session(session_id, 30_000)
          result = process_result!(messages, session_id)

          assert result["result"] ==
                   "seed=#{seed_value} create=#{wrote} overwrite=#{wrote} pwd=#{workspace}",
                 "work mode #{mode} for #{subject}"

          assert File.exists?(marker) == (wrote == 1), "work mode #{mode} for #{subject}"

          if wrote == 0 do
            assert File.read!(seed) == seed_value <> "\n",
                   "work mode #{mode} for #{subject} overwrote the seeded file"
          else
            assert File.read!(seed) == "bad\n",
                   "work mode #{mode} for #{subject} did not overwrite the seeded file"
          end
        end
      end
    end
  end

  describe "missing or kernel-refused bubblewrap refuses a process turn without running the program" do
    for {subject, index} <- Enum.with_index([:stdin, :argv, :codex]) do
      test "#{subject}: a missing or kernel-refused bubblewrap gives the fixed refusal and the program never runs" do
        subject = Enum.at([:stdin, :argv, :codex], unquote(index))
        id = Ecto.UUID.generate()
        workspace = bound_workspace!(id)
        marker = Path.join(workspace, "iso-ran-marker")

        body =
          "printf ran > #{sh_quote(marker)}\n" <>
            process_answer(subject, ~S("iso-ran"))

        {root, program} = process_program(subject, body)

        # The same stand-in is reachable on the host too, so a launch that
        # fell back to host resolution would still write the marker.
        previous_path = System.get_env("PATH")
        System.put_env("PATH", root <> ":" <> (previous_path || ""))

        on_exit(fn ->
          if previous_path,
            do: System.put_env("PATH", previous_path),
            else: System.delete_env("PATH")
        end)

        assert System.find_executable(process_name(subject)) == program

        issue = process_issue(id)

        # Positive control: through the real bubblewrap the same program
        # runs and writes the marker.
        session_id = process_start(subject, issue, workspace)
        messages = collect_session(session_id, 30_000)

        assert %{"result" => "iso-ran"} =
                 process_result!(messages, session_id)

        assert File.read!(marker) == "ran"
        File.rm!(marker)

        # Missing bubblewrap, injected: refusal before any session start.
        # The collection (which waits for the worker to exit and drains
        # late tuples) runs while the mock is still installed.
        messages =
          with_mock Bubblewrap, [:passthrough], binary: fn -> nil end do
            session_id = process_start(subject, issue, workspace)
            messages = collect_session(session_id, 30_000)
            assert_refusal_transcript!(messages, session_id, :missing)
            messages
          end

        refute File.exists?(marker)

        [{:turn_ended_with_error, _session_id, reason}] = messages
        process_refusal_owner_text!(reason)

        # Kernel-refused bubblewrap, real: a copy of /usr/bin/bwrap the
        # kernel refuses (proved on the host by denied_bwrap!/0). The
        # session starts, then the same bare refusal ends it.
        Application.put_env(:cympho, :codex_bwrap_path, denied_bwrap!())
        session_id = process_start(subject, issue, workspace)
        messages = collect_session(session_id, 30_000)
        assert_refusal_transcript!(messages, session_id, :denied)
        refute File.exists?(marker)

        {:turn_ended_with_error, ^session_id, reason} = List.last(messages)
        process_refusal_owner_text!(reason)
      end
    end

    # Asserts the owner-facing text for a refusal reason is the fixed
    # blocked-runtime sentence with no setup detail. Takes the reason
    # from the received terminal message. Returns :ok.
    defp process_refusal_owner_text!(reason) do
      assert Cympho.Adapters.Error.comment(reason, adapter: "process") ==
               "Runtime blocked: Local agent isolation is unavailable. " <>
                 "Check that bubblewrap is installed and allowed to run."

      assert Cympho.Adapters.Error.run_attrs(reason, %{}, adapter: "process") == %{
               error_reason: "Runtime blocked",
               log_excerpt: nil,
               run_metadata: %{
                 "adapter_error" => %{
                   "adapter" => "process",
                   "category" => "runtime_blocked",
                   "hint" => "Check that bubblewrap is installed and allowed to run.",
                   "message" => "Local agent isolation is unavailable.",
                   "title" => "Runtime blocked"
                 }
               }
             }

      :ok
    end
  end

  describe "cancelling a process turn leaves no process of the recorded host tree" do
    for {subject, index} <- Enum.with_index([:stdin, :argv, :codex]) do
      test "#{subject}: the gated program and its background descendant are gone when the cancellation is reported" do
        subject = Enum.at([:stdin, :argv, :codex], unquote(index))
        id = Ecto.UUID.generate()
        workspace = bound_workspace!(id)
        issue = process_issue(id)

        {_root, program} =
          process_gated_program(subject, process_answer(subject, ~S("iso-done")))

        deadline = System.monotonic_time(:millisecond) + 5_000
        session_id = process_start(subject, issue, workspace)
        identity = process_gate_identity(session_id, program, workspace, deadline)

        assert :ok = AdapterSessions.cancel(session_id, :iso_cancel)

        messages = await_terminal(session_id, 30_000)

        assert gone?(identity),
               "recorded host processes outlived the cancel: #{inspect(identity)}"

        messages = finish_session(session_id, messages, 30_000)

        assert {:turn_ended_with_error, ^session_id, {:cancelled, :iso_cancel}} =
                 turn_terminal!(messages, session_id)
      end
    end
  end

  describe "a stalled or overlong process turn leaves no process of its recorded host tree" do
    for {subject, subject_index} <- Enum.with_index([:stdin, :argv, :codex]),
        {cause, cause_index} <- Enum.with_index([:stall, :max_run]) do
      test "#{subject} #{cause}: the recorded host tree is gone when the timeout ends the turn" do
        subject = Enum.at([:stdin, :argv, :codex], unquote(subject_index))
        cause = Enum.at([:stall, :max_run], unquote(cause_index))

        # The gate is never released, so the program stays silent until a
        # deadline ends the turn: a stalled turn gets only the 6 second
        # stall timeout, while an overlong turn keeps a far-off stall
        # timeout and only the 6 second absolute cap can end it. The
        # timeout under test is 6 seconds in both causes.
        {timeout_ms, reason} =
          case cause do
            :stall -> {6_000, :timeout}
            :max_run -> {120_000, :max_run_timeout}
          end

        if cause == :max_run, do: process_timeout_cap!(6_000)

        id = Ecto.UUID.generate()
        workspace = bound_workspace!(id)

        {_root, program} =
          process_gated_program(subject, process_answer(subject, ~S("iso-done")))

        issue = process_issue(id)
        launched_at = System.monotonic_time(:millisecond)
        deadline = launched_at + 5_000
        session_id = process_start(subject, issue, workspace, timeout_ms: timeout_ms)
        identity = process_gate_identity(session_id, program, workspace, deadline)

        messages = await_terminal(session_id, 30_000)
        received_at = System.monotonic_time(:millisecond)

        assert gone?(identity),
               "recorded host processes outlived the timeout: #{inspect(identity)}"

        assert received_at - launched_at >= 6_000

        messages = finish_session(session_id, messages, 30_000)

        assert {:turn_ended_with_error, ^session_id, ^reason} =
                 turn_terminal!(messages, session_id)
      end
    end

    # Sets the absolute run cap the adapter reads when it starts its
    # deadlines, restoring the previous value on test exit. Takes the cap
    # in milliseconds.
    defp process_timeout_cap!(max_run_ms) do
      previous = Application.fetch_env(:cympho, :adapter_max_run_ms)
      Application.put_env(:cympho, :adapter_max_run_ms, max_run_ms)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:cympho, :adapter_max_run_ms, value)
          :error -> Application.delete_env(:cympho, :adapter_max_run_ms)
        end
      end)

      :ok
    end
  end

  describe "an output flood ends the turn and leaves no process of the recorded host tree" do
    for {subject, index} <- Enum.with_index([:stdin, :argv, :codex]) do
      test "#{subject}: the flooding program and its background child are gone at the output cap" do
        subject = Enum.at([:stdin, :argv, :codex], unquote(index))
        id = Ecto.UUID.generate()
        workspace = bound_workspace!(id)
        issue = process_issue(id)

        # Numbered lines with a bounded burst well past the cap, then an
        # idle sleep: after the relay stops at the cap the writer stays
        # alive but idle (for a bounded time) until the port cleanup kills
        # it, so a failed reap cannot leave a spinning writer behind and
        # the numbers tell the tail from the head of the stream. The idle
        # fallback is comfortably longer than the 30 second window in
        # which the terminal is awaited below, so the program's natural
        # exit cannot stand in for a reap within that window.
        flood =
          ~S|iso_n=1; while [ "$iso_n" -le 4000 ]; do printf 'iso-flood-%06d\n' "$iso_n"; iso_n=$((iso_n + 1)); done; /usr/bin/sleep 120|

        {_root, program} = process_gated_program(subject, flood)

        deadline = System.monotonic_time(:millisecond) + 5_000

        session_id =
          process_start(subject, issue, workspace, extra_opts: [max_output_bytes: 16_384])

        identity = process_gate_identity(session_id, program, workspace, deadline)

        # Anchor the terminal window at gate release, so a delay before
        # receiving cannot extend it past the generator's idle fallback.
        terminal_deadline = System.monotonic_time(:millisecond) + 30_000
        release_gate!(Path.join(workspace, "iso-gate"))

        remaining = max(terminal_deadline - System.monotonic_time(:millisecond), 1)
        messages = await_terminal(session_id, remaining)

        assert gone?(identity),
               "recorded host processes outlived the flood: #{inspect(identity)}"

        messages = finish_session(session_id, messages, 30_000)

        assert {:turn_ended_with_error, ^session_id, {:output_limit_exceeded, 16_384, tail}} =
                 turn_terminal!(messages, session_id)

        assert byte_size(tail) in 1..8_192
        assert String.ends_with?(tail, "\n")

        numbers =
          for line <- tail |> String.replace_suffix("\n", "") |> String.split("\n") do
            assert line =~ ~r/\Aiso-flood-\d{6}\z/
            line |> String.trim_leading("iso-flood-") |> String.to_integer()
          end

        assert numbers != []
        assert numbers == Enum.to_list(hd(numbers)..List.last(numbers))
        assert hd(numbers) > 1
        assert 900 in numbers
      end
    end
  end

  describe "the death of the run's owner leaves no process of the recorded host tree" do
    for {subject, index} <- Enum.with_index([:stdin, :argv, :codex]) do
      test "#{subject}: owner death while the program is gated leaves no recorded process" do
        subject = Enum.at([:stdin, :argv, :codex], unquote(index))
        id = Ecto.UUID.generate()
        workspace = bound_workspace!(id)
        issue = process_issue(id)

        # The stall timeout is far beyond the observation window and the
        # absolute cap stays above it too, so only the owner's death can end
        # this turn: a stall or deadline reap cannot stand in for it.
        assert Cympho.Adapters.RunDeadline.default_max_run_ms() > 120_000

        {_root, program} =
          process_gated_program(subject, process_answer(subject, ~S("iso-done")))

        test_pid = self()

        # The owner is both the process that starts the run and the recipient
        # of its messages, as the orchestrator is. It waits only for a bounded
        # time, and the on_exit below kills it if this test fails first. The
        # capture deadline is taken inside the owner, immediately before it
        # starts the turn, so owner scheduling time cannot consume the
        # budget the identity capture is allowed.
        owner =
          spawn(fn ->
            deadline = System.monotonic_time(:millisecond) + 5_000

            session_id =
              process_start(subject, issue, workspace,
                recipient: self(),
                register_cleanup: false,
                timeout_ms: 120_000
              )

            send(test_pid, {:process_owner_death_session, session_id, deadline})

            receive do
              :process_owner_death_stop -> :ok
            after
              120_000 -> :ok
            end
          end)

        on_exit(fn -> Process.exit(owner, :kill) end)
        assert_receive {:process_owner_death_session, session_id, deadline}, 10_000
        session_cleanup!(session_id)

        identity = process_gate_identity(session_id, program, workspace, deadline)

        assert {:ok, worker} = AdapterSessions.owner(session_id)
        ref = Process.monitor(worker)

        send(owner, :process_owner_death_stop)
        assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 5_000
        assert gone?(identity), "recorded host processes outlived the owner: #{inspect(identity)}"
      end
    end
  end

  describe "a completed process turn leaves no process of the recorded host tree" do
    for {subject, index} <- Enum.with_index([:stdin, :argv, :codex]) do
      test "#{subject}: a completed turn that left a background child leaves no process of the recorded host tree" do
        subject = Enum.at([:stdin, :argv, :codex], unquote(index))
        id = Ecto.UUID.generate()
        workspace = bound_workspace!(id)

        {_root, program} =
          process_gated_program(subject, process_answer(subject, ~S("iso-done")))

        issue = process_issue(id)
        deadline = System.monotonic_time(:millisecond) + 5_000
        session_id = process_start(subject, issue, workspace)
        identity = process_gate_identity(session_id, program, workspace, deadline)

        release_gate!(Path.join(workspace, "iso-gate"))

        messages = await_terminal(session_id, 30_000)

        assert gone?(identity),
               "recorded host processes outlived the completed turn: #{inspect(identity)}"

        messages = finish_session(session_id, messages, 30_000)

        assert {:turn_completed, ^session_id, result} = turn_terminal!(messages, session_id)
        assert result["result"] == "iso-done"
      end
    end
  end

  describe "health and availability checks prepare no sandbox launch and run no stand-in" do
    for subject <- [:stdin, :argv, :codex] do
      test "#{subject}: health and availability are answered with no marker and no sandbox prepared" do
        subject = unquote(subject)
        workspace = bound_workspace!()
        marker = Path.join(workspace, "iso-health-ran")

        # Either program leaves the marker in the bound checkout if it runs,
        # on the host or through the sandbox: the stand-in by its bare name,
        # and a fake host `which` placed first on the host PATH. The config
        # carries the checkout as its working directory, so a health path
        # that ran a command would run it there; a direct run of the
        # stand-in with that working directory proves the marker works.
        touch = "printf ran > #{sh_quote(marker)}"
        {root, program} = process_program(subject, touch)
        stand_in!(root, "which", touch)

        assert {"", 0} = System.cmd(program, [], cd: workspace)
        assert File.read!(marker) == "ran"
        File.rm!(marker)

        previous_path = System.fetch_env!("PATH")
        System.put_env("PATH", root <> ":" <> previous_path)
        on_exit(fn -> System.put_env("PATH", previous_path) end)

        config = Map.put(process_config(subject, 120_000), "cwd", workspace)

        # Passthrough only: every LocalSandbox call keeps its real behaviour
        # and is recorded, so a launch preparation or self-test on the
        # health path would be counted here.
        with_mock LocalSandbox, [:passthrough], [] do
          assert %{status: :healthy, message: "Command available (no health check)"} =
                   ProcessAdapter.health_check(config)

          assert ProcessAdapter.available?(config)
          assert ProcessAdapter.available?()
          assert_not_called(LocalSandbox.prepare(:_))
          assert_not_called(LocalSandbox.prepare(:_, :_))
          assert_not_called(LocalSandbox.self_test())
          assert_not_called(LocalSandbox.self_test(:_))
        end

        refute File.exists?(marker)
      end
    end
  end

  # Starts one native Codex turn for `issue` in `workspace` delivering to
  # `recipient`, registers bounded session cleanup at once, and returns
  # `{session_id, deadline}`, where `deadline` is the five-second capture
  # deadline taken immediately before the turn starts so a gated caller can
  # pass it unchanged to the identity capture. `config` merges over the
  # fixture defaults (a synthetic key, an unreachable upstream and a 120 s
  # stall timeout), so a turn that is not testing the timeout keeps the long
  # stall budget and a timeout turn passes its own shorter "timeout".
  defp codex_start_turn(issue, workspace, recipient, config) do
    deadline = System.monotonic_time(:millisecond) + 5_000
    session = native_codex_run(issue, workspace, recipient, config)
    session_cleanup!(session)
    {session, deadline}
  end

  # Writes `body` as the scenario the installed dispatcher runs in
  # `workspace` and returns its path.
  defp codex_scenario!(workspace, body) do
    stand_in!(workspace, ".cympho-iso-scenario", body)
  end

  # Writes a gated scenario whose `then_fragment` runs once the gate in the
  # workspace is released; the ready marker and the gate are named iso-ready
  # and iso-gate. Returns the scenario path.
  defp codex_gated_scenario!(workspace, then_fragment) do
    codex_scenario!(workspace, gate_script("iso-ready", "iso-gate", then_fragment))
  end

  # Captures the host identity of a gated turn waiting at its gate: waits
  # for the ready marker, records the dispatcher process tree and requires
  # a live background descendant in it, all by the one monotonic
  # millisecond `deadline`. `session` is the turn's session id. Returns the
  # identity map.
  defp codex_capture_gated!(session, workspace, deadline) do
    gated_identity!(
      session,
      "/usr/local/libexec/cympho-test/codex",
      Path.join(workspace, "iso-ready"),
      deadline
    )
  end

  describe "the native Codex adapter contained in bubblewrap" do
    setup do
      native_codex!()
      :ok
    end

    test "a contained turn runs at the workspace with only the adapter environment, a private home layout and no host data" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)
      controls = host_controls!(workspace)
      {_service_name, secret} = controls.env

      # The capability and Codex home checks only add yes/no flags to the
      # report; the values themselves are never printed.
      capability = ~S"""
      case "$CYMPHO_PROVIDER_CAPABILITY" in "") iso_report="$iso_report;iso_cap=30" ;; *) iso_report="$iso_report;iso_cap=31" ;; esac
      if [ -d "$CODEX_HOME" ]; then iso_report="$iso_report;iso_codex_home=31"; else iso_report="$iso_report;iso_codex_home=30"; fi
      """

      env_pairs = [
        {"CYMPHO_RUN_ID", "run-iso"},
        {"CYMPHO_ISSUE_ID", issue_id},
        {"CODEX_HOME", "/home/codex/.codex"}
      ]

      probe = probe_script(controls, :all, env_pairs, "/usr/local/bin:/usr/bin:/bin")

      answer = process_answer(:codex, ~S("$iso_report"))

      codex_scenario!(workspace, probe <> capability <> answer)

      # The turn runs with the service secret as its provider key, so the
      # argv and environment scans below search for the key actually handed
      # to the adapter.
      {session, _deadline} =
        codex_start_turn(
          %{id: issue_id, title: "iso", description: "iso"},
          workspace,
          self(),
          %{"api_key" => secret}
        )

      messages = collect_session(session, 30_000)

      assert {:turn_completed, ^session,
              %{"result" => text, "usage" => %{"input_tokens" => 3, "output_tokens" => 2}}} =
               turn_terminal!(messages, session)

      report = parse_probe(text)
      names = codex_env_names()

      # The home assertions are a layout check: the home path is /home/codex
      # and /home lists only codex. They do not prove the home is fresh for
      # this turn, because its host directory is not knowable to compare.
      assert_contained(report, controls,
        cwd: "/workspace",
        home: "/home/codex",
        homes: ["codex"],
        managed: :absent,
        tmp: [],
        env: names,
        values: ["CYMPHO_RUN_ID", "CYMPHO_ISSUE_ID", "CODEX_HOME"],
        stdin_file?: true
      )

      # The prompt arrives through the prompt file; the names inside are
      # exactly the adapter's own set plus the run identity; the selected
      # run and issue values hold, the provider capability is nonempty and
      # the Codex home directory exists; the synthetic key is in none of
      # the launch arguments the dispatcher forwarded.
      assert report["stdin"] == "iso codex prompt\n"

      # ISO_NOT_FORWARDED is supplied with the turn but is not among the
      # expected names, so this exact match proves it was not forwarded.
      assert Enum.sort(report["env"] -- ["PWD"]) == Enum.sort(names)
      assert text =~ ";iso_cap=31"
      assert text =~ ";iso_codex_home=31"
      assert ["exec", "--ignore-user-config" | _args] = report["argv"]
      assert List.last(report["argv"]) == "-"
      refute Enum.any?(report["argv"], &String.contains?(&1, secret))

      # In-bound execution, shown apart from the hidden controls.
      assert report["wrote"]
      assert File.exists?(Path.join(workspace, "iso-probe-write"))
    end

    test "a nonzero exit after a valid final message ends in the status error and never completes" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)

      scenario = codex_agent_line(sh_quote("iso done")) <> "\nexit 7\n"
      codex_scenario!(workspace, scenario)

      {session, _deadline} =
        codex_start_turn(
          %{id: issue_id, title: "iso", description: "iso"},
          workspace,
          self(),
          %{}
        )

      messages = collect_session(session, 30_000)

      assert {:turn_ended_with_error, ^session, "Codex exited with status 7: " <> shown} =
               turn_terminal!(messages, session)

      # The status error carries the scenario output unchanged: the valid
      # final message is in it, decoded here rather than searched for.
      assert Jason.decode!(String.trim(shown)) == %{
               "type" => "item.completed",
               "item" => %{"type" => "agent_message", "text" => "iso done"}
             }
    end

    # The environment names the adapter sets for a plain checkout with no
    # Git transport mounts: its own variables, two Git config entries, the
    # provider capability it adds for its proxy, and the run identity.
    defp codex_env_names do
      ~w(HOME CODEX_HOME PATH TERM LANG LC_ALL USER LOGNAME SHELL TMPDIR
         CYMPHO_WORKSPACE AGENT_HOME GIT_TERMINAL_PROMPT GIT_CONFIG_NOSYSTEM
         GIT_CONFIG_GLOBAL GIT_ALLOW_PROTOCOL GIT_PROTOCOL_FROM_USER
         GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME
         GIT_COMMITTER_EMAIL GIT_CONFIG_COUNT GIT_CONFIG_KEY_0
         GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1
         CYMPHO_PROVIDER_CAPABILITY CYMPHO_RUN_ID CYMPHO_ISSUE_ID)
    end
  end

  describe "native Codex checkout writes follow the issue work mode" do
    setup do
      native_codex!()
      :ok
    end

    # One test per mode so each failure names its mode. Each checkout is
    # seeded with a token file holding a different value and with a file
    # holding known contents: the scenario reads the token from its working
    # directory (proving which checkout is bound), tries to create a new
    # file and to overwrite the seeded one, and answers with both verdicts.
    # The host then checks the token, the created file and the seeded
    # contents for exactly this mode's checkout.
    for {mode, create_expected, over_expected, seed_expected} <- [
          {:planning, "refused", "refused", "seeded-original\n"},
          {:ask, "refused", "refused", "seeded-original\n"},
          {:standard, "wrote", "wrote", "changed\n"}
        ] do
      test "the #{mode} mode #{if mode == :standard, do: "writes", else: "refuses writes in"} its bound checkout" do
        mode = unquote(mode)
        create_expected = unquote(create_expected)
        over_expected = unquote(over_expected)
        seed_expected = unquote(seed_expected)

        issue_id = Ecto.UUID.generate()
        workspace = bound_workspace!(issue_id)
        token = "iso-token-#{mode}"
        File.write!(Path.join(workspace, "iso-token"), token <> "\n")
        File.write!(Path.join(workspace, "iso-seeded"), "seeded-original\n")

        # The writes are tried in subshells, so a refused write does not end
        # the scenario before it can answer.
        scenario =
          "iso_t=$(cat iso-token)\n" <>
            "iso_w=refused\n" <>
            "if ( : > iso-readonly-write ) 2>/dev/null; then iso_w=wrote; fi\n" <>
            "iso_o=refused\n" <>
            "if ( printf 'changed\\n' > iso-seeded ) 2>/dev/null; then iso_o=wrote; fi\n" <>
            codex_agent_line(~S["write=$iso_w over=$iso_o token=$iso_t pwd=$(pwd -P)"])

        codex_scenario!(workspace, scenario)

        issue = %{id: issue_id, title: "iso", description: "iso", work_mode: mode}

        {session, _deadline} = codex_start_turn(issue, workspace, self(), %{})
        messages = collect_session(session, 30_000)

        assert {:turn_completed, ^session, %{"result" => result}} =
                 turn_terminal!(messages, session)

        assert result ==
                 "write=#{create_expected} over=#{over_expected} token=#{token} pwd=/workspace",
               "work mode #{inspect(mode)} answered #{inspect(result)}"

        assert File.exists?(Path.join(workspace, "iso-readonly-write")) ==
                 (create_expected == "wrote"),
               "work mode #{inspect(mode)} left the host checkout changed"

        assert File.read!(Path.join(workspace, "iso-seeded")) == seed_expected,
               "work mode #{inspect(mode)} changed the seeded checkout file"
      end
    end
  end

  describe "a missing or refused bubblewrap ends a native Codex turn in the fixed refusal without running the scenario" do
    setup do
      native_codex!()
      :ok
    end

    # Positive control: the same scenario through the real bubblewrap runs,
    # completes with its answer and leaves its marker, so the marker checks
    # below mean the scenario never ran.
    test "the refusal scenario runs and completes through the real bubblewrap" do
      {workspace, session} = codex_refusal_start()
      messages = collect_session(session, 30_000)

      assert {:turn_completed, ^session, %{"result" => "iso-ran"}} =
               turn_terminal!(messages, session)

      assert File.exists?(Path.join(workspace, "iso-ran"))
    end

    # Missing, injected: config cannot hide the real bubblewrap, which the
    # lookup falls back to, so Bubblewrap.binary/0 is mocked to nil. The
    # lookup runs before any port is opened, so no session is announced.
    test "a missing bubblewrap (injected) ends in the fixed refusal before any session is announced and the scenario never runs" do
      with_mock Bubblewrap, [:passthrough], binary: fn -> nil end do
        {workspace, session} = codex_refusal_start()
        messages = collect_session(session, 30_000)
        assert_refusal_transcript!(messages, session, :missing)
        refute File.exists?(Path.join(workspace, "iso-ran"))
      end
    end

    # Kernel-refused, real: a copy of the real bubblewrap without its
    # distribution profile, proved refused on the host first by
    # denied_bwrap!/0 and selected through :codex_bwrap_path (restored by
    # the module setup). The calling shell opens and the session is
    # announced before bubblewrap itself refuses.
    test "a kernel-refused copy of bubblewrap ends in the fixed refusal after the session is announced and the scenario never runs" do
      Application.put_env(:cympho, :codex_bwrap_path, denied_bwrap!())
      {workspace, session} = codex_refusal_start()
      messages = collect_session(session, 30_000)
      assert_refusal_transcript!(messages, session, :denied)
      refute File.exists?(Path.join(workspace, "iso-ran"))
    end

    # The owner-facing failure record for the fixed refusal keeps no setup
    # detail, even when a diagnostic was already recorded against the run.
    test "the fixed refusal keeps no setup detail in the owner-facing failure record" do
      attrs =
        Cympho.Adapters.Error.run_attrs(:local_isolation_unavailable, %{},
          adapter: "codex",
          detail: "synthetic setup detail"
        )

      assert attrs.log_excerpt == nil
      assert attrs.error_reason == "Runtime blocked"
      refute inspect(attrs) =~ "synthetic setup detail"
      assert attrs.run_metadata["adapter_error"]["category"] == "runtime_blocked"

      assert attrs.run_metadata["adapter_error"]["message"] ==
               "Local agent isolation is unavailable."

      refute Map.has_key?(attrs.run_metadata["adapter_error"], "detail")
      refute Map.has_key?(attrs.run_metadata["adapter_error"], "raw")
    end

    # Starts one turn whose scenario leaves the iso-ran marker and answers
    # that it ran, in a fresh bound checkout. codex_start_turn/4 registers
    # the bounded session cleanup as soon as the session id is known.
    defp codex_refusal_start do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)

      scenario =
        "( : > iso-ran ) 2>/dev/null\n" <>
          codex_agent_line(sh_quote("iso-ran")) <> "\n"

      codex_scenario!(workspace, scenario)

      {session, _deadline} =
        codex_start_turn(
          %{id: issue_id, title: "iso", description: "iso"},
          workspace,
          self(),
          %{}
        )

      {workspace, session}
    end
  end

  describe "cancelling a native Codex turn leaves no process of the recorded host tree" do
    setup do
      native_codex!()
      :ok
    end

    test "every recorded host process is gone when the cancelled terminal arrives" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)
      codex_gated_scenario!(workspace, "exit 0")

      # No "timeout" is passed: the fixture default is a 120 s stall budget,
      # so a stall cannot produce the cancelled outcome asserted below.
      {session, deadline} =
        codex_start_turn(
          %{id: issue_id, title: "iso", description: "iso"},
          workspace,
          self(),
          %{}
        )

      identity = codex_capture_gated!(session, workspace, deadline)

      assert :ok = AdapterSessions.cancel(session, :iso_cancel)
      messages = await_terminal(session, 30_000)
      assert gone?(identity), "recorded host processes outlived the cancel: #{inspect(identity)}"
      messages = finish_session(session, messages, 10_000)

      assert {:turn_ended_with_error, ^session, {:cancelled, :iso_cancel}} =
               turn_terminal!(messages, session)
    end
  end

  describe "a stalled native Codex turn leaves no recorded host process" do
    setup do
      native_codex!()
      :ok
    end

    test "every recorded host process is gone when the stall timeout terminal arrives" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)
      codex_gated_scenario!(workspace, "exit 0")

      # Taken at launch so the terminal time can be judged against the
      # configured stall interval below.
      started_at = System.monotonic_time(:millisecond)

      {session, deadline} =
        codex_start_turn(
          %{id: issue_id, title: "iso", description: "iso"},
          workspace,
          self(),
          %{"timeout" => 6_000}
        )

      # The gate is never released, so the scenario stays silent and the
      # stall timer is the only thing that can end the turn. The tree must
      # be recorded live within the five-second capture deadline, ahead of
      # the six-second stall timeout; if capture cannot finish in that
      # window the capture fails loudly instead of passing on an already
      # torn-down tree.
      identity = codex_capture_gated!(session, workspace, deadline)

      messages = await_terminal(session, 30_000)
      received_at = System.monotonic_time(:millisecond)

      assert gone?(identity),
             "recorded host processes outlived the stall timeout: #{inspect(identity)}"

      assert received_at - started_at >= 6_000,
             "the stall timeout terminal arrived sooner than the configured six seconds"

      messages = finish_session(session, messages, 10_000)

      assert {:turn_ended_with_error, ^session, :timeout} = turn_terminal!(messages, session)
    end
  end

  describe "an output flood past the limit leaves no recorded host process" do
    setup do
      native_codex!()
      :ok
    end

    test "the recorded host tree is gone when the output-limit terminal arrives and the retained tail holds the latest numbered lines" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)

      # Fixed-width numbered lines, so the retained tail can be judged by
      # number: the first line is long gone and a late line is present.
      flood =
        "iso_n=1\n" <>
          "while :; do printf 'iso-flood-%06d\\n' \"$iso_n\"; iso_n=$((iso_n + 1)); done"

      codex_gated_scenario!(workspace, flood)

      # Sets only the output limit; the stall timeout stays at the long
      # default so only the flood can end this turn.
      {session, deadline} =
        codex_start_turn(
          %{id: issue_id, title: "iso", description: "iso"},
          workspace,
          self(),
          %{"max_output_bytes" => 16_384}
        )

      identity = codex_capture_gated!(session, workspace, deadline)

      release_gate!(Path.join(workspace, "iso-gate"))

      messages = await_terminal(session, 30_000)
      assert gone?(identity), "recorded host processes outlived the flood: #{inspect(identity)}"
      messages = finish_session(session, messages, 10_000)

      assert {:turn_ended_with_error, ^session, {:output_limit_exceeded, 16_384, tail}} =
               turn_terminal!(messages, session)

      # The tail holds whole numbered lines from the end of the flood: every
      # line is well formed, the numbers run consecutively, the first flood
      # line is no longer in it and a late line (the limit holds over nine
      # hundred of these 17-byte lines) is.
      assert byte_size(tail) in 1..8_192
      assert String.ends_with?(tail, "\n")

      numbers =
        tail
        |> String.replace_suffix("\n", "")
        |> String.split("\n")
        |> Enum.map(fn line ->
          assert Regex.match?(~r/^iso-flood-\d{6}$/, line),
                 "tail line is not a whole flood line: #{inspect(line)}"

          line |> String.trim_leading("iso-flood-") |> String.to_integer()
        end)

      assert numbers != []
      assert hd(numbers) > 1, "the first flood line is still in the retained tail"
      assert List.last(numbers) >= 900, "no late flood line is in the retained tail"
      assert numbers == Enum.to_list(hd(numbers)..List.last(numbers))
    end
  end

  describe "when the recipient of a native Codex turn dies, no recorded host process remains" do
    setup do
      native_codex!()
      :ok
    end

    test "the recorded host tree is gone when the worker exits after the recipient dies" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)
      codex_gated_scenario!(workspace, "exit 0")

      # The recipient itself starts the turn with itself as recipient and
      # stays alive holding the session id, so only its own death can end
      # this turn. The test process stays alive as a bystander. The stall
      # timeout sits far beyond the whole observation window, so the stall
      # timer cannot take the place of the recipient-death path.
      test_pid = self()

      owner =
        spawn(fn ->
          deadline = System.monotonic_time(:millisecond) + 5_000

          session =
            native_codex_run(
              %{id: issue_id, title: "iso", description: "iso"},
              workspace,
              self(),
              %{"timeout" => 120_000}
            )

          send(test_pid, {:iso_owner_session, self(), session, deadline})

          receive do
            :never -> :ok
          end
        end)

      on_exit(fn ->
        if Process.alive?(owner), do: Process.exit(owner, :kill)
      end)

      assert_receive {:iso_owner_session, ^owner, session, deadline}, 10_000
      session_cleanup!(session)

      identity = codex_capture_gated!(session, workspace, deadline)

      assert {:ok, worker} = AdapterSessions.owner(session)
      worker_ref = Process.monitor(worker)

      Process.exit(owner, :kill)

      assert_receive {:DOWN, ^worker_ref, :process, ^worker, :normal}, 10_000

      assert gone?(identity),
             "recorded host processes outlived the recipient: #{inspect(identity)}"
    end
  end

  describe "a completed native Codex turn leaves no background descendant" do
    setup do
      native_codex!()
      :ok
    end

    test "every recorded host process is gone when the completed turn reports its result" do
      issue_id = Ecto.UUID.generate()
      workspace = bound_workspace!(issue_id)

      # The scenario waits at its gate with a background descendant running,
      # then prints one final message and ends the turn.
      codex_gated_scenario!(workspace, codex_agent_line(sh_quote("iso done")))

      {session, deadline} =
        codex_start_turn(
          %{id: issue_id, title: "iso", description: "iso"},
          workspace,
          self(),
          %{}
        )

      identity = codex_capture_gated!(session, workspace, deadline)

      release_gate!(Path.join(workspace, "iso-gate"))

      messages = await_terminal(session, 30_000)

      assert gone?(identity),
             "recorded host processes outlived the completed turn: #{inspect(identity)}"

      messages = finish_session(session, messages, 10_000)

      assert {:turn_completed, ^session, %{"result" => "iso done"}} =
               turn_terminal!(messages, session)
    end
  end

  describe "the native Codex readiness probe fails honestly when Codex cannot answer" do
    setup do
      native_codex!()
      codex_probe_server_key!()
      :ok
    end

    test "through real bubblewrap with no scenario the probe reports an ordinary nonzero exit, not readiness" do
      assert Bubblewrap.binary() == "/usr/bin/bwrap"

      # The probe makes its own empty workspace, so the installed dispatcher
      # finds no scenario there and exits nonzero without answering. The
      # probe must report that ordinary failure, never readiness. Watching
      # the classification call proves the dispatcher's own exit is what
      # the probe judged: the input it classified carries status 97 and
      # the dispatcher's no-scenario line.
      test_pid = self()

      with_mock LocalSandbox, [:passthrough],
        setup_failure?: fn output, status ->
          send(test_pid, {:iso_probe_classification, output, status})
          passthrough([output, status])
        end do
        assert {:error, :exited_nonzero} = codex_probe_result()
      end

      assert_receive {:iso_probe_classification, output, 97}, 10_000

      assert String.starts_with?(
               output,
               "cympho test codex: no ./.cympho-iso-scenario in the working directory"
             )
    end

    test "through a bubblewrap copy the kernel refuses the probe reports a setup failure, not readiness" do
      codex_probe_denied_bwrap!()

      # The copy is proved refused on the host first. Pointed at the probe,
      # its refused setup must be reported as a setup failure, never as an
      # ordinary answer or readiness.
      assert {:error, :sandbox_setup_failed} = codex_probe_result()
    end

    # Runs the adapter readiness probe once with a bounded deadline.
    defp codex_probe_result do
      CodexAdapter.probe("Reply with the single word: ready", nil, timeout_ms: 30_000)
    end

    # Sets the synthetic server key the probe reads from application config,
    # restoring the previous value (or its absence) on exit.
    defp codex_probe_server_key! do
      previous = Application.fetch_env(:cympho, :openai_api_key)
      Application.put_env(:cympho, :openai_api_key, "iso-synthetic-server-key")

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:cympho, :openai_api_key, value)
          :error -> Application.delete_env(:cympho, :openai_api_key)
        end
      end)

      :ok
    end

    # Points the adapter at the proven-denied bubblewrap copy until test
    # exit, restoring the previous configuration, and asserts the adapter
    # resolves that copy as its bubblewrap.
    defp codex_probe_denied_bwrap! do
      denied = denied_bwrap!()
      previous = Application.fetch_env(:cympho, :codex_bwrap_path)
      Application.put_env(:cympho, :codex_bwrap_path, denied)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:cympho, :codex_bwrap_path, value)
          :error -> Application.delete_env(:cympho, :codex_bwrap_path)
        end
      end)

      assert Bubblewrap.binary() == denied
      denied
    end
  end
end
