defmodule Cympho.Adapters.CodexAdapter do
  @moduledoc """
  Adapter for OpenAI Codex CLI.

  Spawns a `codex` CLI process and communicates via stdin/stdout using JSON
  output mode. Emits the standard session message protocol.
  """

  @behaviour Cympho.Adapters.Adapter

  @impl true
  def execution_class, do: :local_process

  alias Cympho.Adapters.{
    Bubblewrap,
    LocalSandbox,
    OutputLimit,
    ProviderFailure,
    ProviderProxy,
    RunDeadline,
    RuntimeTimeout
  }

  @default_model "o4-mini"
  @model_options [
    {"GPT-5.5", "gpt-5.5"},
    {"GPT-5.4", "gpt-5.4"},
    {"GPT-5.4 mini", "gpt-5.4-mini"},
    {"GPT-5.4 nano", "gpt-5.4-nano"},
    {"Codex mini latest", "codex-mini-latest"},
    {"o4-mini", "o4-mini"},
    {"GPT-4.1", "gpt-4.1"}
  ]
  @default_timeout 300_000
  @max_timeout 3_600_000
  @probe_timeout_ms 90_000
  @probe_cleanup_grace_ms 8_000
  @probe_output_limit 65_536
  @sandbox_workspace "/workspace"
  @sandbox_home "/home/codex"
  @provider_capability_env "CYMPHO_PROVIDER_CAPABILITY"
  @sandbox_ssh_socket "/run/cympho/ssh-agent.sock"
  @sandbox_known_hosts "/run/cympho/known_hosts"
  @safe_path "/usr/local/bin:/usr/bin:/bin"
  @runtime_identity_keys ~w(
    CYMPHO_RUN_ID
    CYMPHO_ISSUE_ID
    CYMPHO_AGENT_ID
    CYMPHO_COMPANY_ID
    CYMPHO_PROJECT_ID
    CYMPHO_GOAL_ID
  )

  def default_model, do: @default_model

  def model_options do
    (@model_options ++ configured_model_options())
    |> Enum.uniq_by(fn {_label, value} -> value end)
  end

  @impl true
  def run(issue, agent_id, recipient_pid, opts) when is_pid(recipient_pid) do
    session_id = make_ref()
    config = opts[:config] || %{}

    _worker =
      Cympho.AdapterSessions.spawn_registered(session_id, opts, fn ->
        Process.flag(:trap_exit, true)
        # See Cympho.AgentRunner: a brutally killed orchestrator never runs its
        # cancel path, so without this the CLI outlives its owner.
        Process.monitor(recipient_pid)

        try do
          do_run(session_id, issue, agent_id, recipient_pid, config, opts)
        rescue
          exception ->
            send(
              recipient_pid,
              {:turn_ended_with_error, session_id, {:adapter_crash, Exception.message(exception)}}
            )
        catch
          kind, reason ->
            send(
              recipient_pid,
              {:turn_ended_with_error, session_id, {:adapter_exit, kind, reason}}
            )
        after
          Cympho.AdapterSessions.unregister(session_id)
        end
      end)

    session_id
  end

  def adapter_additions_bytes(_config \\ %{}), do: 1

  defp do_run(session_id, issue, agent_id, recipient_pid, config, opts) do
    with :ok <-
           Cympho.Workspace.verify_launch_checkout(
             issue,
             opts[:runtime_context],
             configured_cwd(config, opts)
           ),
         {:ok, prompt} <- build_prompt(issue, agent_id, opts, config) do
      Cympho.PromptTelemetry.attach_to_run(opts, prompt, %{"adapter" => "codex"})

      case run_codex(session_id, issue, prompt, config, opts, recipient_pid) do
        {:ok, output} ->
          send(recipient_pid, {:turn_completed, session_id, output})

        {:error, reason, raw} ->
          send(recipient_pid, turn_error(session_id, reason, raw))

        {:error, reason} ->
          send(recipient_pid, {:turn_ended_with_error, session_id, reason})
      end
    else
      {:error, reason} ->
        send(recipient_pid, {:turn_ended_with_error, session_id, reason})
    end
  end

  defp build_prompt(issue, agent_id, opts, config) do
    case Keyword.get(opts, :budgeted_prompt) do
      prompt when is_binary(prompt) ->
        {:ok, prompt}

      _ ->
        prompt_runtime_context = prompt_runtime_context(Keyword.get(opts, :runtime_context))
        additions = Keyword.get(opts, :adapter_additions_bytes, 1)

        prompt_opts =
          opts
          |> Keyword.put(:runtime_context, prompt_runtime_context)
          |> Keyword.put_new(:config, config)
          |> Keyword.put(:adapter_additions_bytes, additions)

        case Cympho.AgentPrompt.build_budgeted(issue, agent_id, prompt_opts) do
          {:ok, prompt, _meta} ->
            {:ok, prompt}

          {:error, {:prompt_input_budget_exceeded, _details} = error} ->
            {:error, error}
        end
    end
  end

  @doc false
  def prompt_runtime_context(%Cympho.RuntimeContext{} = context) do
    env =
      context.env
      |> Map.new()
      |> Map.put("CYMPHO_WORKSPACE", @sandbox_workspace)
      |> Map.put("AGENT_HOME", @sandbox_workspace)

    %{context | cwd: @sandbox_workspace, env: env}
  end

  def prompt_runtime_context(context), do: context

  @efforts ~w(low medium high xhigh max)

  defp effort_args(level) when level in @efforts,
    do: ["-c", ~s(model_reasoning_effort="#{level}")]

  defp effort_args(_level), do: []

  defp run_codex(session_id, issue, prompt, config, opts, recipient_pid) do
    try do
      codex_bin = find_codex_binary()
      # The other local adapters refuse a missing bubblewrap with this fixed reason too.
      bwrap_bin = Bubblewrap.binary() || throw(:local_isolation_unavailable)
      model = config[:model] || config["model"] || @default_model
      timeout = RuntimeTimeout.resolve(config, default_ms: @default_timeout)
      api_key = resolve_api_key(config, opts) || raise "OpenAI API key not configured"
      upstream_base_url = provider_base_url(config, opts)

      cwd = configured_cwd(config, opts)

      isolated_issue_workspace? =
        isolated_issue_workspace?(issue, cwd, Keyword.get(opts, :runtime_context))

      read_only_work_mode? = read_only_work_mode?(issue)

      with_provider_proxy(upstream_base_url, api_key, timeout, fn proxy ->
        args =
          [
            "exec",
            "--ignore-user-config"
          ] ++
            provider_args(ProviderProxy.base_url(proxy)) ++
            shell_environment_args(opts, cwd) ++
            permission_args(isolated_issue_workspace?, read_only_work_mode?) ++
            ["--model", to_string(model)] ++
            effort_args(config[:reasoning_effort] || config["reasoning_effort"]) ++
            [
              "--skip-git-repo-check",
              "--color",
              "never",
              "--json",
              "-"
            ]

        with_private_file("prompt", prompt <> "\n", fn prompt_path ->
          limit = OutputLimit.effective(opts, config)

          {shell, shell_args} =
            OutputLimit.wrapped_command(
              bwrap_bin,
              bwrap_args(
                codex_bin,
                args,
                cwd,
                ProviderProxy.capability(proxy),
                read_only_work_mode?,
                opts
              ),
              limit,
              true
            )

          env = clean_port_env([{"CYMPHO_PROMPT_FILE", prompt_path}])

          port_opts =
            [
              :binary,
              :exit_status,
              :use_stdio,
              :stderr_to_stdout,
              {:args, shell_args},
              {:env, env}
            ] ++ cwd_opt(config, opts)

          with_port(
            {:spawn_executable, String.to_charlist(shell)},
            port_opts,
            session_id,
            opts,
            fn port ->
              send(recipient_pid, {:session_started, session_id})

              # Ordinary error outcomes keep the buffered output: it may hold
              # the usage Codex reported before the turn failed. A refused
              # sandbox setup keeps none.
              case collect_output(port, "", timeout, session_id, recipient_pid, limit) do
                {:ok, raw} ->
                  secrets = Cympho.Secrets.Redaction.runtime_secrets(opts[:runtime_context])

                  with :ok <- ProviderFailure.detect(raw, secrets),
                       {:ok, _result} = ok <- parse_codex_output(raw) do
                    ok
                  else
                    {:error, reason} -> {:error, reason, raw}
                  end

                error ->
                  error
              end
            end
          )
        end)
      end)
    rescue
      e ->
        {:error, "Codex process failed: #{inspect(e)}"}
    catch
      :local_isolation_unavailable -> {:error, :local_isolation_unavailable}
    end
  end

  @doc "Checks whether the server's Codex runtime answers a prompt in containment."
  @spec probe(String.t(), String.t() | nil, keyword()) :: :ok | {:error, atom()}
  def probe(prompt, model, opts) do
    deadline =
      System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @probe_timeout_ms)

    case missing_prerequisites(%{}) do
      [] ->
        with_probe_worker(deadline, fn cwd, deadline, owner ->
          run_probe(prompt, model || @default_model, cwd, deadline, owner)
        end)

      _missing ->
        {:error, :missing_prerequisites}
    end
  end

  defp run_probe(prompt, model, cwd, deadline, owner) do
    upstream = provider_base_url(%{}, [])

    with_private_file("prompt", prompt <> "\n", fn prompt_path ->
      with {:ok, remaining} <- probe_remaining(deadline, owner) do
        with_provider_proxy(upstream, get_api_key(%{}), remaining, fn proxy ->
          args =
            ["exec", "--ignore-user-config"] ++
              provider_args(ProviderProxy.base_url(proxy)) ++
              shell_environment_args([], cwd, &no_git_transport/2) ++
              permission_args(false, true) ++
              ["--model", model, "--skip-git-repo-check", "--color", "never", "--json", "-"]

          argv =
            bwrap_args(
              find_codex_binary(),
              args,
              cwd,
              ProviderProxy.capability(proxy),
              true,
              [],
              &no_git_transport/2
            )

          {shell, shell_args} =
            OutputLimit.wrapped_command(find_bwrap_binary(), argv, @probe_output_limit, true)

          launch = %{
            executable: shell,
            args: shell_args,
            env: clean_port_env([{"CYMPHO_PROMPT_FILE", prompt_path}]),
            cd: cwd
          }

          with {:ok, output, status} <- probe_port(launch, deadline, owner, @probe_output_limit) do
            probe_answer(output, status)
          end
        end)
        |> case do
          {:error, {:provider_proxy_unavailable, _reason}} ->
            {:error, :provider_proxy_unavailable}

          result ->
            result
        end
      end
    end)
  end

  defp probe_answer(output, status) do
    cond do
      LocalSandbox.setup_failure?(output, status) ->
        {:error, :sandbox_setup_failed}

      status != 0 ->
        {:error, :exited_nonzero}

      ProviderFailure.detect(output, []) != :ok ->
        {:error, :answer_failed}

      match?({:ok, _}, output |> String.split("\n") |> decode_events() |> final_agent_message()) ->
        :ok

      true ->
        {:error, :no_answer}
    end
  end

  @doc false
  # Shared with the Claude readiness probe.
  def with_probe_worker(deadline, fun) do
    with_port_worker(deadline, fn deadline, owner ->
      with_probe_workspace(&fun.(&1, deadline, owner))
    end)
  end

  @doc false
  # The worker owns the port and must stay alive until it finishes reaping,
  # even if its caller goes away.
  def with_port_worker(deadline, fun) do
    caller = self()

    task =
      Task.Supervisor.async_nolink(Cympho.TaskSupervisor, fn ->
        Process.flag(:trap_exit, true)
        owner = Process.monitor(caller)

        try do
          with {:ok, _remaining} <- probe_remaining(deadline, owner) do
            fun.(deadline, owner)
          end
        rescue
          _exception -> {:error, :probe_failed}
        catch
          :exit, _reason -> {:error, :probe_failed}
        end
      end)

    case Task.yield(
           task,
           max(deadline - System.monotonic_time(:millisecond), 0) + @probe_cleanup_grace_ms
         ) do
      {:ok, result} ->
        result

      {:exit, _reason} ->
        {:error, :probe_failed}

      nil ->
        Task.ignore(task)
        {:error, :timeout}
    end
  end

  defp with_probe_workspace(fun) do
    with {:ok, tmp} <- Bubblewrap.realpath(System.tmp_dir!()),
         cwd =
           Path.join(
             tmp,
             "cympho-probe-workspace-" <>
               Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
           ),
         {_, 0} <- System.cmd("/bin/mkdir", ["-m", "700", "--", cwd], stderr_to_stdout: true) do
      try do
        fun.(cwd)
      after
        File.rm_rf(cwd)
      end
    else
      _error -> {:error, :workspace_unavailable}
    end
  end

  defp probe_remaining(deadline, owner) do
    receive do
      {:DOWN, ^owner, :process, _caller, _reason} -> {:error, :owner_down}
    after
      0 ->
        case deadline - System.monotonic_time(:millisecond) do
          remaining when remaining > 0 -> {:ok, remaining}
          _expired -> {:error, :timeout}
        end
    end
  end

  @doc false
  # Shared with the Claude readiness probe.
  def probe_port(launch, deadline, owner, output_limit) do
    with {:ok, _remaining} <- probe_remaining(deadline, owner) do
      with_open_port(
        {:spawn_executable, launch.executable},
        [
          :binary,
          :exit_status,
          :use_stdio,
          :stderr_to_stdout,
          args: launch.args,
          env: launch.env,
          cd: launch.cd
        ],
        &collect_probe_output(&1, deadline, owner, output_limit, "")
      )
    end
  rescue
    _exception -> {:error, :port_failed}
  end

  defp collect_probe_output(port, deadline, owner, output_limit, output) do
    with {:ok, remaining} <- probe_remaining(deadline, owner) do
      receive do
        {^port, {:data, data}} when byte_size(output) + byte_size(data) > output_limit ->
          {:error, :output_limit_exceeded}

        {^port, {:data, data}} ->
          collect_probe_output(port, deadline, owner, output_limit, output <> data)

        {^port, {:exit_status, status}} ->
          {:ok, output, status}

        {:DOWN, ^owner, :process, _caller, _reason} ->
          {:error, :owner_down}

        {:EXIT, ^port, reason} when reason != :normal ->
          {:error, :port_failed}
      after
        remaining -> {:error, :timeout}
      end
    end
  end

  defp with_provider_proxy(upstream_base_url, api_key, timeout, fun) do
    proxy_timeout = min(timeout, 600_000)

    case ProviderProxy.start(
           upstream_base_url: upstream_base_url,
           api_key: api_key,
           timeout_ms: proxy_timeout,
           receive_timeout_ms: min(proxy_timeout, 60_000)
         ) do
      {:ok, proxy} ->
        try do
          fun.(proxy)
        after
          ProviderProxy.stop(proxy)
        end

      {:error, reason} ->
        {:error, {:provider_proxy_unavailable, reason}}
    end
  end

  defp with_port(open_spec, port_opts, session_id, runtime_opts, fun) do
    with_open_port(open_spec, port_opts, fn port ->
      case mark_local_process_started(session_id, runtime_opts) do
        :ok -> fun.(port)
        {:error, :runtime_admission_start_failed} = error -> error
      end
    end)
  end

  defp with_open_port(open_spec, port_opts, fun) do
    port = Port.open(open_spec, port_opts)

    try do
      fun.(port)
    after
      close_port(port)
    end
  end

  defp close_port(port) when is_port(port) do
    Cympho.PortKiller.close_and_await(port)
  end

  defp close_port(_port), do: :ok

  defp mark_local_process_started(session_id, opts) do
    with :ok <- Cympho.AdapterSessions.local_process_started(session_id) do
      mark_runtime_local_process_started(opts)
    else
      _error -> {:error, :runtime_admission_start_failed}
    end
  end

  defp mark_runtime_local_process_started(opts) do
    case Keyword.get(opts, :runtime_admission_claim) do
      {token, server, _execution_class} when is_reference(token) ->
        mark_runtime_local_process_started(token, server)

      {token, server} when is_reference(token) ->
        mark_runtime_local_process_started(token, server)

      _none ->
        :ok
    end
  end

  defp mark_runtime_local_process_started(token, server) do
    case Cympho.RuntimeAdmission.local_process_started(token, server) do
      :ok -> :ok
      _error -> {:error, :runtime_admission_start_failed}
    end
  end

  defp collect_output(port, acc, timeout, session_id, recipient_pid, limit)
       when is_integer(timeout) do
    collect_output(port, acc, RunDeadline.new(timeout), session_id, recipient_pid, limit)
  end

  defp collect_output(port, acc, %RunDeadline{} = deadline, session_id, recipient_pid, limit) do
    receive do
      {^port, {:data, data}} when byte_size(acc) + byte_size(data) > limit ->
        close_port(port)
        # The relay stops at limit + 1 bytes, so acc <> data stays bounded; this
        # chunk may complete the usage event.
        output = acc <> data

        # Native Codex always runs through bubblewrap, so a crossing while a
        # setup diagnostic may still be pending reports no tail and no buffered
        # output at all; the diagnostic text must not be treated as Codex
        # output, so no usage is read from it.
        if LocalSandbox.setup_prefix_pending?(output) do
          {:error, {:output_limit_exceeded, limit, ""}}
        else
          {:error, {:output_limit_exceeded, limit, OutputLimit.tail(acc, data)}, output}
        end

      {^port, {:data, data}} ->
        collect_output(
          port,
          acc <> data,
          RunDeadline.observe(deadline, data, session_id, recipient_pid),
          session_id,
          recipient_pid,
          limit
        )

      {:EXIT, ^port, _reason} ->
        collect_output(port, acc, deadline, session_id, recipient_pid, limit)

      {^port, {:exit_status, 0}} ->
        {:ok, acc}

      {^port, {:exit_status, code}} ->
        # Codex always starts through bubblewrap: a refused setup gets the fixed reason
        # the other local adapters return, without bubblewrap's own output.
        if LocalSandbox.setup_failure?(acc, code),
          do: {:error, :local_isolation_unavailable},
          else: {:error, "Codex exited with status #{code}: #{acc}", acc}

      {:cancel_session, ^session_id, reason} ->
        close_port(port)
        # Output delivered before the cancel was handled may hold usage.
        {:error, {:cancelled, reason}, acc <> drain_port_data(port)}

      {:DOWN, _ref, :process, ^recipient_pid, _reason} ->
        # Owner orchestrator died without cancelling us. See Cympho.AgentRunner.
        close_port(port)
        {:error, :owner_down}
    after
      RunDeadline.wait_ms(deadline) ->
        # `codex exec --json` prints an event per step, so the stall timer alone
        # resets forever. The absolute deadline is what actually ends the run.
        case RunDeadline.expired(deadline) do
          nil ->
            collect_output(port, acc, deadline, session_id, recipient_pid, limit)

          :max_run ->
            close_port(port)
            {:error, :max_run_timeout, acc}

          :stall ->
            close_port(port)
            {:error, :timeout, acc}
        end
    end
  end

  defp with_private_file(prefix, content, fun) do
    private_dir =
      Path.join(
        System.tmp_dir!(),
        "cympho-codex-#{prefix}-#{Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)}"
      )

    :ok = File.mkdir(private_dir)

    try do
      :ok = File.chmod(private_dir, 0o700)
      path = Path.join(private_dir, "value")
      {:ok, io} = File.open(path, [:write, :binary, :exclusive])

      try do
        :ok = File.chmod(path, 0o600)
        :ok = IO.binwrite(io, content)
      after
        File.close(io)
      end

      fun.(path)
    after
      File.rm_rf(private_dir)
    end
  end

  @doc false
  def parse_codex_output(raw) do
    raw = String.trim(raw)

    if raw == "" do
      {:error, :no_output}
    else
      parse_codex_lines(String.split(raw, "\n"), raw)
    end
  end

  @doc false
  # Shared with the process adapter. Once the port is closed nothing more
  # arrives, so this collects the output it had already delivered.
  def drain_port_data(port, acc \\ "") do
    receive do
      {^port, {:data, data}} -> drain_port_data(port, acc <> data)
    after
      0 -> acc
    end
  end

  @doc false
  # Shared with the process adapter's codex preset. Codex reports usage only
  # on `turn.completed`, so a failed turn carries it whenever that event was
  # buffered, with or without a usable final message.
  def turn_error(session_id, reason, raw) do
    case raw |> String.split("\n") |> decode_events() |> final_usage() do
      nil -> {:turn_ended_with_error, session_id, reason}
      usage -> {:turn_ended_with_error, session_id, reason, %{"usage" => usage}}
    end
  end

  defp parse_codex_lines(lines, raw) do
    parsed = decode_events(lines)

    case final_agent_message(parsed) do
      {:ok, text} ->
        result = %{"result" => text}

        result =
          case final_usage(parsed) do
            nil -> result
            usage -> Map.put(result, "usage", usage)
          end

        {:ok, result}

      :error when length(parsed) == 1 ->
        {:ok, hd(parsed)}

      :error ->
        {:error, {:parse_error, raw}}
    end
  end

  defp decode_events(lines) do
    lines
    |> Enum.map(&Jason.decode/1)
    |> Enum.filter(fn
      {:ok, _} -> true
      _ -> false
    end)
    |> Enum.map(fn {:ok, m} -> m end)
  end

  defp final_agent_message(events) do
    events
    |> Enum.reverse()
    |> Enum.find_value(:error, fn
      %{"type" => "item.completed", "item" => %{"type" => "agent_message", "text" => text}}
      when is_binary(text) and text != "" ->
        {:ok, text}

      _event ->
        false
    end)
  end

  defp final_usage(events) do
    events
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{"type" => "turn.completed", "usage" => usage} when is_map(usage) -> usage
      _event -> nil
    end)
  end

  defp find_codex_binary do
    System.find_executable("codex") || raise "codex binary not found in PATH"
  end

  defp resolve_api_key(config, opts) do
    runtime_env = Keyword.get(opts, :env, %{}) || runtime_context_env(opts[:runtime_context])

    first_present([
      config[:api_key],
      config["api_key"],
      runtime_env["OPENAI_API_KEY"],
      runtime_env[:OPENAI_API_KEY],
      Application.get_env(:cympho, :openai_api_key),
      System.get_env("OPENAI_API_KEY")
    ])
  end

  defp provider_base_url(config, opts) do
    base_url =
      first_present([
        config[:base_url],
        config["base_url"],
        config[:endpoint],
        config["endpoint"],
        runtime_env_value(opts, "OPENAI_BASE_URL")
      ])

    if is_binary(base_url) and String.trim(base_url) != "" do
      String.trim(base_url)
    else
      "https://api.openai.com/v1"
    end
  end

  defp provider_args(proxy_base_url) do
    provider =
      ~s(model_providers.cympho_runtime={name="Cympho runtime",base_url=#{Jason.encode!(proxy_base_url)},wire_api="responses",auth={command="/usr/bin/printenv",args=[#{Jason.encode!(@provider_capability_env)}],timeout_ms=5000,refresh_interval_ms=0,cwd=#{Jason.encode!(@sandbox_workspace)}}})

    ["-c", ~s(model_provider="cympho_runtime"), "-c", provider]
  end

  defp shell_environment_args(opts, cwd, transport \\ &git_transport/2) do
    {_mounts, env} = transport.(opts, cwd)

    set =
      env
      |> Enum.sort_by(fn {key, _value} -> key end)
      |> Enum.map_join(",", fn {key, value} ->
        "#{Jason.encode!(key)}=#{Jason.encode!(value)}"
      end)

    [
      "-c",
      ~s(shell_environment_policy={inherit="none",ignore_default_excludes=false,experimental_use_profile=false,set={#{set}}})
    ]
  end

  defp permission_args(isolated_issue_workspace?, true) do
    [
      "-c",
      ~s(approval_policy="never"),
      "-c",
      ~s(default_permissions="cympho_read_only_workspace"),
      "-c",
      read_only_workspace_permission_profile(isolated_issue_workspace?),
      "-c",
      ~s(projects={#{Jason.encode!(@sandbox_workspace)}={trust_level="untrusted"}})
    ]
  end

  defp permission_args(true, false) do
    [
      "-c",
      ~s(approval_policy="never"),
      "-c",
      ~s(default_permissions="cympho_issue_workspace"),
      "-c",
      issue_workspace_permission_profile(),
      "-c",
      ~s(projects={#{Jason.encode!(@sandbox_workspace)}={trust_level="untrusted"}})
    ]
  end

  defp permission_args(false, false) do
    [
      "-c",
      ~s(approval_policy="never"),
      "-c",
      ~s(default_permissions="cympho_restricted_workspace"),
      "-c",
      restricted_workspace_permission_profile(),
      "-c",
      ~s(projects={#{Jason.encode!(@sandbox_workspace)}={trust_level="untrusted"}})
    ]
  end

  defp issue_workspace_permission_profile do
    filesystem =
      [
        ~s(":workspace_roots"={".git"="write"}),
        ~s("/proc"="deny")
      ]
      |> Enum.join(",")

    ~s(permissions.cympho_issue_workspace={extends=":workspace",filesystem={#{filesystem}},network={enabled=true}})
  end

  defp read_only_workspace_permission_profile(network_enabled?) do
    filesystem =
      [
        ~s(":workspace_roots"={".git"="deny"}),
        ~s("/proc"="deny")
      ]
      |> Enum.join(",")

    ~s(permissions.cympho_read_only_workspace={extends=":read-only",filesystem={#{filesystem}},network={enabled=#{network_enabled?}}})
  end

  defp restricted_workspace_permission_profile do
    filesystem =
      [
        ~s(":workspace_roots"={".git"="deny"}),
        ~s("/proc"="deny")
      ]
      |> Enum.join(",")

    ~s(permissions.cympho_restricted_workspace={extends=":workspace",filesystem={#{filesystem}},network={enabled=false}})
  end

  defp find_bwrap_binary do
    case Bubblewrap.binary() do
      nil -> raise "bubblewrap binary not found; Codex runs require OS-level containment"
      path -> path
    end
  end

  defp bwrap_args(
         codex_bin,
         codex_args,
         cwd,
         capability,
         read_only_work_mode?,
         opts,
         transport \\ &git_transport/2
       ) do
    workspace = Bubblewrap.direct_real_directory!(cwd, "Codex workspace")
    {git_mounts, sandbox_env} = transport.(opts, workspace)
    sandbox_env = Map.put(sandbox_env, @provider_capability_env, capability)

    Bubblewrap.namespace_args() ++
      ["--clearenv"] ++
      sandbox_setenv_args(sandbox_env) ++
      [
        "--ro-bind",
        "/usr",
        "/usr"
      ] ++
      Bubblewrap.usr_merged_symlink_args() ++
      [
        "--dev",
        "/dev",
        "--tmpfs",
        "/tmp",
        "--tmpfs",
        "/home",
        "--dir",
        @sandbox_home,
        "--dir",
        Path.join(@sandbox_home, ".codex"),
        "--tmpfs",
        "/run",
        "--dir",
        "/run/cympho",
        "--proc",
        "/proc",
        "--dir",
        "/etc",
        "--dir",
        "/etc/ssl"
      ] ++
      Bubblewrap.system_ro_bind_args() ++
      [
        "--dir",
        @sandbox_workspace
      ] ++
      workspace_mount_args(workspace, read_only_work_mode?) ++
      git_mounts ++
      [
        "--chdir",
        @sandbox_workspace,
        "--",
        to_string(codex_bin)
        | codex_args
      ]
  end

  defp workspace_mount_args(workspace, true),
    do: ["--ro-bind", workspace, @sandbox_workspace]

  defp workspace_mount_args(workspace, false),
    do: ["--bind", workspace, @sandbox_workspace]

  defp read_only_work_mode?(%{work_mode: mode})
       when mode in [:planning, :ask, "planning", "ask"],
       do: true

  defp read_only_work_mode?(%{"work_mode" => mode})
       when mode in [:planning, :ask, "planning", "ask"],
       do: true

  defp read_only_work_mode?(_issue), do: false

  defp sandbox_setenv_args(env) do
    env
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.flat_map(fn {key, value} -> ["--setenv", key, value] end)
  end

  defp sandbox_env(opts) do
    runtime_env = Keyword.get(opts, :env, %{}) || runtime_context_env(opts[:runtime_context])

    runtime_identity =
      @runtime_identity_keys
      |> Enum.flat_map(fn key ->
        case Map.get(runtime_env, key) || Map.get(runtime_env, String.to_atom(key)) do
          value when is_binary(value) and value != "" -> [{key, value}]
          value when is_list(value) and value != [] -> [{key, List.to_string(value)}]
          _value -> []
        end
      end)
      |> Map.new()

    Map.merge(
      %{
        "HOME" => @sandbox_home,
        "CODEX_HOME" => Path.join(@sandbox_home, ".codex"),
        "PATH" => @safe_path,
        "TERM" => "dumb",
        "LANG" => "C.UTF-8",
        "LC_ALL" => "C.UTF-8",
        "USER" => "cympho",
        "LOGNAME" => "cympho",
        "SHELL" => "/bin/sh",
        "TMPDIR" => "/tmp",
        "CYMPHO_WORKSPACE" => @sandbox_workspace,
        "AGENT_HOME" => @sandbox_workspace,
        "GIT_TERMINAL_PROMPT" => "0",
        "GIT_CONFIG_NOSYSTEM" => "1",
        "GIT_CONFIG_GLOBAL" => "/dev/null",
        "GIT_ALLOW_PROTOCOL" => "https:ssh",
        "GIT_PROTOCOL_FROM_USER" => "0",
        "GIT_AUTHOR_NAME" => "Cympho Agent",
        "GIT_AUTHOR_EMAIL" => "cympho@llmotions.com",
        "GIT_COMMITTER_NAME" => "Cympho Agent",
        "GIT_COMMITTER_EMAIL" => "cympho@llmotions.com"
      },
      runtime_identity
    )
  end

  defp no_git_transport(opts, _workspace), do: {[], sandbox_env(opts)}

  defp git_transport(opts, workspace) do
    env = opts |> sandbox_env() |> Map.merge(git_config_env(workspace))
    socket = System.get_env("CYMPHO_CODEX_SSH_AUTH_SOCK")
    known_hosts = System.get_env("CYMPHO_CODEX_KNOWN_HOSTS")

    with {:ok, real_socket} <- Bubblewrap.direct_real_socket(socket),
         {:ok, real_known_hosts} <- Bubblewrap.direct_real_file(known_hosts) do
      ssh_command =
        "/usr/bin/ssh -F /dev/null -o IdentityAgent=#{@sandbox_ssh_socket} " <>
          "-o UserKnownHostsFile=#{@sandbox_known_hosts} -o StrictHostKeyChecking=yes"

      mounts = [
        "--bind",
        real_socket,
        @sandbox_ssh_socket,
        "--ro-bind",
        real_known_hosts,
        @sandbox_known_hosts
      ]

      git_env =
        Map.merge(env, %{
          "SSH_AUTH_SOCK" => @sandbox_ssh_socket,
          "GIT_SSH_COMMAND" => ssh_command
        })

      {mounts, git_env}
    else
      _reason -> {[], env}
    end
  end

  defp git_config_env(workspace) do
    entries =
      [
        {"credential.helper", ""},
        {"protocol.ext.allow", "never"}
      ] ++ github_https_rewrite(workspace)

    entries
    |> Enum.with_index()
    |> Enum.reduce(%{"GIT_CONFIG_COUNT" => to_string(length(entries))}, fn {{key, value}, index},
                                                                           env ->
      env
      |> Map.put("GIT_CONFIG_KEY_#{index}", key)
      |> Map.put("GIT_CONFIG_VALUE_#{index}", value)
    end)
  end

  defp github_https_rewrite(workspace) do
    with {:ok, origin, 0} <-
           Cympho.Workspace.git_inspect(workspace, ["remote", "get-url", "origin"]),
         origin <- String.trim(origin),
         %URI{
           scheme: "https",
           host: host,
           path: path,
           userinfo: nil,
           query: nil,
           fragment: nil
         } <- URI.parse(origin),
         true <- String.downcase(host || "") == "github.com",
         repo_path when is_binary(repo_path) <- github_repo_path(path) do
      ssh_url = "git@github.com:" <> repo_path
      [{"url.#{ssh_url}.insteadOf", origin}]
    else
      _reason -> []
    end
  end

  defp github_repo_path(path) do
    segments = path |> to_string() |> String.trim("/") |> String.split("/", trim: true)

    case segments do
      [owner, repo] ->
        if valid_github_segment?(owner) and valid_github_segment?(repo) do
          Enum.join([owner, repo], "/")
        end

      _segments ->
        nil
    end
  end

  defp valid_github_segment?(segment) do
    segment not in ["", ".", ".."] and String.match?(segment, ~r/\A[A-Za-z0-9_.-]+\z/)
  end

  defp isolated_issue_workspace?(issue, cwd, runtime_context) when is_binary(cwd) do
    case trusted_repository_fingerprint(issue, cwd, runtime_context) do
      {:ok, repository_fingerprint} ->
        issue_id = issue_id(issue)
        root = Cympho.Workspace.workspace_root() |> Path.expand()
        workspace = issue_id |> Cympho.Workspace.workspace_path() |> Path.expand()
        git_dir = Path.join(workspace, ".git")

        with true <- Path.expand(cwd) == workspace,
             true <- Path.dirname(workspace) == root,
             {:ok, %File.Stat{type: :directory}} <- File.lstat(root),
             {:ok, %File.Stat{type: :directory}} <- File.lstat(workspace),
             {:ok, %File.Stat{type: :directory}} <- File.lstat(git_dir),
             {:ok, real_root} <- Bubblewrap.realpath(root),
             {:ok, real_workspace} <- Bubblewrap.realpath(workspace),
             {:ok, real_git_dir} <- Bubblewrap.realpath(git_dir),
             true <- real_workspace == Path.join(real_root, Path.basename(workspace)),
             true <- real_git_dir == Path.join(real_workspace, ".git"),
             true <- workspace_origin_matches?(real_workspace, repository_fingerprint) do
          true
        else
          _reason -> false
        end

      :error ->
        false
    end
  end

  defp isolated_issue_workspace?(_issue, _cwd, _runtime_context), do: false

  defp trusted_repository_fingerprint(
         issue,
         cwd,
         %Cympho.RuntimeContext{
           issue_id: context_issue_id,
           project_id: context_project_id,
           cwd: context_cwd,
           metadata: metadata
         }
       )
       when is_binary(context_issue_id) and is_binary(context_project_id) and
              is_binary(context_cwd) and is_map(metadata) do
    issue_repository_fingerprint = Map.get(metadata, "project_repository_fingerprint")

    if context_issue_id == issue_id(issue) and
         context_project_id == issue_project_id(issue) and
         Path.expand(context_cwd) == Path.expand(cwd) and
         valid_repository_fingerprint?(issue_repository_fingerprint) do
      {:ok, issue_repository_fingerprint}
    else
      :error
    end
  end

  defp trusted_repository_fingerprint(_issue, _cwd, _runtime_context), do: :error

  defp valid_repository_fingerprint?(fingerprint) when is_binary(fingerprint) do
    String.match?(fingerprint, ~r/\A[0-9a-f]{64}\z/)
  end

  defp valid_repository_fingerprint?(_fingerprint), do: false

  defp workspace_origin_matches?(workspace, expected_fingerprint) do
    with {:ok, origin, 0} <-
           Cympho.Workspace.git_inspect(workspace, ["remote", "get-url", "origin"]),
         {:ok, actual_fingerprint} <- Cympho.Workspace.repository_fingerprint(origin) do
      Plug.Crypto.secure_compare(actual_fingerprint, expected_fingerprint)
    else
      _reason -> false
    end
  end

  defp issue_id(%{id: issue_id}) when not is_nil(issue_id), do: to_string(issue_id)
  defp issue_id(%{"id" => issue_id}) when not is_nil(issue_id), do: to_string(issue_id)
  defp issue_id(_issue), do: nil

  defp issue_project_id(%{project_id: project_id}) when not is_nil(project_id),
    do: to_string(project_id)

  defp issue_project_id(%{"project_id" => project_id}) when not is_nil(project_id),
    do: to_string(project_id)

  defp issue_project_id(_issue), do: nil

  defp configured_cwd(config, opts) do
    opts[:cwd] || config[:cwd] || config["cwd"]
  end

  defp runtime_env_value(opts, key) do
    env = Keyword.get(opts, :env, %{}) || runtime_context_env(opts[:runtime_context])
    Map.get(env, key) || Map.get(env, String.to_atom(key))
  end

  defp first_present(values) do
    Enum.find(values, fn
      value when is_binary(value) -> String.trim(value) != ""
      value when is_list(value) -> value != []
      nil -> false
      _value -> true
    end)
  end

  defp cwd_opt(config, opts) do
    case configured_cwd(config, opts) do
      nil -> []
      cwd -> [{:cd, cwd}]
    end
  end

  defp runtime_context_env(%Cympho.RuntimeContext{env: env}) when is_map(env), do: env
  defp runtime_context_env(_), do: %{}

  def clean_port_env(env) do
    replacements = MapSet.new(env, fn {key, _value} -> env_string(key) end)

    removals =
      System.get_env()
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(replacements, &1))
      |> Enum.map(fn key -> {env_charlist(key), false} end)

    removals ++
      Enum.map(env, fn {key, value} ->
        {env_charlist(key), env_charlist(value)}
      end)
  end

  defp env_string(value) when is_binary(value), do: value
  defp env_string(value) when is_list(value), do: List.to_string(value)
  defp env_string(value), do: to_string(value)

  defp env_charlist(value) when is_list(value), do: value
  defp env_charlist(value), do: value |> env_string() |> String.to_charlist()

  @impl true
  def health_check(config) do
    api_key = get_api_key(config)

    cond do
      is_nil(api_key) or api_key == "" ->
        %{
          status: :unhealthy,
          message: "OpenAI API key not configured",
          checked_at: DateTime.utc_now()
        }

      is_nil(System.find_executable("codex")) ->
        %{
          status: :degraded,
          message: "codex binary not found in PATH",
          checked_at: DateTime.utc_now()
        }

      is_nil(Bubblewrap.binary()) ->
        %{
          status: :degraded,
          message: "bubblewrap not found; secure Codex containment is unavailable",
          checked_at: DateTime.utc_now()
        }

      true ->
        %{status: :healthy, message: "Codex adapter ready", checked_at: DateTime.utc_now()}
    end
  end

  @impl true
  def config_schema do
    [
      %{
        key: :api_key,
        type: :string,
        required: true,
        default: nil,
        description: "OpenAI API key"
      },
      %{
        key: :model,
        type: :string,
        required: false,
        default: @default_model,
        options: model_options(),
        description: "Model to use"
      },
      %{
        key: :temperature,
        type: :float,
        required: false,
        default: 0.7,
        description: "Sampling temperature (0.0 - 2.0)"
      },
      %{
        key: :max_tokens,
        type: :integer,
        required: false,
        default: 2000,
        description: "Maximum tokens to generate"
      },
      %{
        key: :timeout,
        type: :integer,
        required: false,
        default: @default_timeout,
        description:
          "CLI process timeout in milliseconds. Prefer timeout_sec for human-entered values."
      },
      %{
        key: :timeout_sec,
        type: :integer,
        required: false,
        default: div(@default_timeout, 1_000),
        description:
          "CLI process timeout in seconds; conflicts with timeout/timeout_ms are rejected."
      }
    ]
  end

  @impl true
  def name, do: "OpenAI Codex"

  @impl true
  def type, do: :codex

  @impl true
  def usage_reporting(_config), do: :tokens

  @impl true
  def available?(config), do: missing_prerequisites(config) == []

  @impl true
  def available? do
    available?(%{})
  end

  @impl true
  def unavailable_reason(config), do: config |> missing_prerequisites() |> Enum.join("; ")

  defp missing_prerequisites(config) do
    api_key = get_api_key(config)

    [
      {is_nil(api_key) or api_key == "", "api_key is required"},
      {is_nil(System.find_executable("codex")), "codex binary not found in PATH"},
      {is_nil(Bubblewrap.binary()),
       "bubblewrap binary not found; Codex runs require OS-level containment"}
    ]
    |> Enum.filter(fn {missing?, _message} -> missing? end)
    |> Enum.map(fn {_missing?, message} -> message end)
  end

  @impl true
  def validate_config(config) do
    with :ok <- validate_api_key(config_value(config, :api_key)),
         :ok <- validate_model(config_value(config, :model)),
         :ok <- validate_temperature(config_value(config, :temperature)),
         :ok <- validate_max_tokens(config_value(config, :max_tokens)),
         :ok <- validate_timeout(config) do
      :ok
    end
  end

  defp config_value(config, key) when is_map(config) and is_atom(key) do
    case Map.fetch(config, key) do
      {:ok, value} -> value
      :error -> Map.get(config, Atom.to_string(key))
    end
  end

  defp config_value(_config, _key), do: nil

  defp get_api_key(config) do
    first_present([
      config[:api_key],
      config["api_key"],
      Application.get_env(:cympho, :openai_api_key),
      System.get_env("OPENAI_API_KEY")
    ])
  end

  defp validate_api_key(nil), do: {:error, "api_key is required"}
  defp validate_api_key(key) when is_binary(key), do: :ok
  defp validate_api_key(_), do: {:error, "api_key must be a string"}

  defp validate_model(nil), do: :ok
  defp validate_model(model) when is_binary(model), do: :ok
  defp validate_model(_), do: {:error, "model must be a string"}

  defp configured_model_options do
    "CYMPHO_CODEX_MODELS"
    |> System.get_env("")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn model -> {model, model} end)
  end

  defp validate_temperature(nil), do: :ok

  defp validate_temperature(temp) when is_float(temp) or is_integer(temp) do
    if temp >= 0.0 and temp <= 2.0,
      do: :ok,
      else: {:error, "temperature must be between 0.0 and 2.0"}
  end

  defp validate_temperature(_), do: {:error, "temperature must be a number"}

  defp validate_max_tokens(nil), do: :ok

  defp validate_max_tokens(tokens) when is_integer(tokens) do
    if tokens > 0, do: :ok, else: {:error, "max_tokens must be positive"}
  end

  defp validate_max_tokens(_), do: {:error, "max_tokens must be an integer"}

  defp validate_timeout(config),
    do: RuntimeTimeout.validate(config, max_ms: @max_timeout, field: "timeout")
end
