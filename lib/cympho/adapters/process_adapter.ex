defmodule Cympho.Adapters.ProcessAdapter do
  @moduledoc """
  Local process/CLI adapter.

  Runs agents as local subprocesses or CLI commands.
  """

  @behaviour Cympho.Adapters.Adapter

  @impl true
  def execution_class, do: :local_process

  alias Cympho.Adapters.LocalSandbox
  alias Cympho.Adapters.RunDeadline
  alias Cympho.Adapters.RuntimeTimeout
  alias Cympho.Adapters.OutputLimit

  @default_timeout 300_000
  @max_timeout 3_600_000
  @utf8_replacement <<0xEF, 0xBF, 0xBD>>

  @impl true
  def run(issue, agent_id, recipient_pid, opts) when is_pid(recipient_pid) do
    session_id = make_ref()

    _worker =
      Cympho.AdapterSessions.spawn_registered(session_id, opts, fn ->
        Process.flag(:trap_exit, true)
        # See Cympho.AgentRunner: a brutally killed orchestrator never runs its
        # cancel path, and every recovery step from there is a database write.
        # Without this the subprocess outlives its owner.
        Process.monitor(recipient_pid)

        try do
          do_run(session_id, issue, agent_id, recipient_pid, opts)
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

  defp do_run(session_id, issue, agent_id, recipient_pid, opts) do
    config = runtime_config(opts[:config] || %{}, opts)

    with :ok <-
           Cympho.Workspace.verify_launch_checkout(
             issue,
             opts[:runtime_context],
             configured_cwd(config)
           ),
         command when command not in [nil, ""] <- command(config),
         {:ok, prompt} <- build_prompt(issue, agent_id, opts, config) do
      Cympho.PromptTelemetry.attach_to_run(opts, prompt, %{"adapter" => "process"})

      start = if LocalSandbox.required?(), do: &start_sandboxed_process/7, else: &start_process/7

      case start.(issue, agent_id, config, recipient_pid, session_id, prompt, opts) do
        {:ok, _pid} ->
          # Process started successfully
          :ok

        {:error, reason} ->
          send(recipient_pid, {:turn_ended_with_error, session_id, reason})
      end
    else
      command when command in [nil, ""] ->
        send(recipient_pid, {:turn_ended_with_error, session_id, :no_command})

      {:error, reason} ->
        send(recipient_pid, {:turn_ended_with_error, session_id, reason})
    end
  end

  defp start_sandboxed_process(
         issue,
         agent_id,
         config,
         recipient_pid,
         session_id,
         prompt,
         runtime_opts
       ) do
    if workspace = configured_cwd(config) do
      stdin = if write_prompt_stdin?(config), do: {:prompt, prompt <> "\n"}, else: :port

      request = %{
        command: command(config),
        operator_command?: false,
        args: build_args(issue, agent_id, config, prompt),
        workspace: workspace,
        read_only?: read_only_work_mode?(issue),
        env: sandbox_env(issue, agent_id, config),
        stdin: stdin,
        provider_file?: false,
        home: :disposable,
        output_limit: OutputLimit.effective(runtime_opts, config)
      }

      with {:ok, launch} <- LocalSandbox.prepare(request) do
        try do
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

          result =
            run_marked_port(port, session_id, runtime_opts, fn port_monitor ->
              collect_process(port_monitor, session_id, recipient_pid, config, runtime_opts)
            end)

          case result do
            {:error, :runtime_admission_start_failed} = error -> error
            _ -> {:ok, self()}
          end
        after
          LocalSandbox.cleanup(launch)
        end
      end
    else
      {:error, :local_workspace_unavailable}
    end
  end

  defp sandbox_env(issue, agent_id, config) do
    issue_and_run_env(issue, agent_id, config)
    |> Map.new()
    |> Map.drop(~w(HOME PATH USER LOGNAME CYMPHO_PROMPT_FILE))
    |> Map.reject(fn {_key, value} -> value == "" end)
  end

  defp read_only_work_mode?(%{work_mode: mode}) when mode in [:planning, :ask, "planning", "ask"],
    do: true

  defp read_only_work_mode?(%{"work_mode" => mode})
       when mode in [:planning, :ask, "planning", "ask"],
       do: true

  defp read_only_work_mode?(_issue), do: false

  defp start_process(issue, agent_id, config, recipient_pid, session_id, prompt, runtime_opts) do
    command = command(config)

    if is_nil(command) or command == "" do
      {:error, :no_command}
    else
      args = build_args(issue, agent_id, config, prompt)
      env = build_env(issue, agent_id, config)
      cwd = configured_cwd(config)

      port_opts = [:binary, :exit_status, :use_stdio, :stderr_to_stdout]

      port_opts =
        if cwd do
          port_opts ++ [cd: cwd]
        else
          port_opts
        end

      port_opts =
        if env != [] do
          port_opts ++ [env: env]
        else
          port_opts
        end

      run_process(
        session_id,
        command,
        args,
        port_opts,
        recipient_pid,
        config,
        prompt,
        runtime_opts
      )

      {:ok, self()}
    end
  end

  defp command(config), do: config[:command] || config["command"]

  defp configured_cwd(config), do: config[:cwd] || config["cwd"]

  defp build_prompt(issue, agent_id, opts, config) do
    case Keyword.get(opts, :budgeted_prompt) do
      prompt when is_binary(prompt) ->
        {:ok, prompt}

      _ ->
        additions = Keyword.get(opts, :adapter_additions_bytes, 1)

        prompt_opts =
          opts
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

  defp build_args(_issue, _agent_id, config, prompt) do
    # Return configured args plus optional model/prompt forwarding args.
    args = config[:args] || config["args"] || []
    model = config[:model] || config["model"]

    codex_json_args(config, args) ++ model_args(config, model) ++ prompt_args(config, prompt)
  end

  # Hires persisted before the codex preset gained `--json` still run in JSON
  # mode: only its events carry the turn's token usage.
  defp codex_json_args(config, args) do
    if codex_preset?(config) and "--json" not in args, do: args ++ ["--json"], else: args
  end

  defp codex_preset?(config),
    do: (config[:process_preset] || config["process_preset"]) == "codex"

  defp model_args(_config, model) when model in [nil, ""], do: []

  defp model_args(config, model) do
    case config[:model_arg_template] || config["model_arg_template"] do
      template when is_list(template) ->
        Enum.map(template, &String.replace(to_string(&1), "{{model}}", to_string(model)))

      _ ->
        []
    end
  end

  defp prompt_args(config, prompt) do
    case config[:prompt_arg_template] || config["prompt_arg_template"] do
      template when is_list(template) ->
        Enum.map(template, &String.replace(to_string(&1), "{{prompt}}", prompt))

      _ ->
        []
    end
  end

  defp build_env(issue, agent_id, config) do
    run_env = issue_and_run_env(issue, agent_id, config)

    host_whitelist =
      ["HOME", "PATH", "USER", "LOGNAME"]
      |> Enum.map(fn key -> {key, System.get_env(key)} end)
      |> Enum.reject(fn {_, val} -> is_nil(val) end)

    # Convert to charlist format for Port.open
    (host_whitelist ++ run_env)
    |> Enum.map(fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
  end

  defp issue_and_run_env(issue, agent_id, config) do
    # Encode issue payload as JSON for the subprocess
    issue_json =
      Jason.encode!(%{
        id: issue.id,
        title: issue.title,
        description: Map.get(issue, :description),
        status: Map.get(issue, :status),
        priority: Map.get(issue, :priority),
        agent_id: agent_id
      })

    base_env = [
      {"ISSUE_PAYLOAD", issue_json},
      {"ISSUE_ID", to_string(issue.id)},
      {"AGENT_ID", to_string(agent_id)}
    ]

    custom_env = config[:env] || config["env"] || %{}
    model_env = model_env(config)

    custom_env_list =
      Map.merge(custom_env, model_env)
      |> Enum.map(fn {k, v} ->
        {to_string(k), to_string(v)}
      end)

    base_env ++ custom_env_list
  end

  defp runtime_config(config, opts) do
    runtime_env = Keyword.get(opts, :env, %{}) || runtime_context_env(opts[:runtime_context])
    cwd = opts[:cwd] || config[:cwd] || config["cwd"]
    configured_env = config[:env] || config["env"] || %{}

    config
    |> Map.delete(:env)
    |> Map.delete("env")
    |> Map.put_new("cwd", cwd)
    |> Map.put("env", Map.merge(configured_env, runtime_env))
  end

  defp runtime_context_env(%Cympho.RuntimeContext{env: env}) when is_map(env), do: env
  defp runtime_context_env(_), do: %{}

  defp model_env(config) do
    model = config[:model] || config["model"]
    key = config[:model_env_key] || config["model_env_key"]

    if model in [nil, ""] or key in [nil, ""] do
      %{}
    else
      %{to_string(key) => to_string(model)}
    end
  end

  defp run_process(
         session_id,
         command,
         args,
         port_opts,
         recipient_pid,
         config,
         prompt,
         runtime_opts
       ) do
    # Use spawn_executable with explicit args to avoid shell injection
    # Resolve command to full path (Port.open requires absolute path)
    resolved_command = resolve_command_path(command)

    case resolved_command do
      nil ->
        send(
          recipient_pid,
          {:turn_ended_with_error, session_id, "command not found: #{command}"}
        )

      command_path ->
        try do
          case with_command_port(
                 command_path,
                 args,
                 port_opts,
                 prompt,
                 config,
                 session_id,
                 runtime_opts,
                 fn port_monitor ->
                   collect_process(port_monitor, session_id, recipient_pid, config, runtime_opts)
                 end
               ) do
            {:error, :runtime_admission_start_failed} ->
              send(
                recipient_pid,
                {:turn_ended_with_error, session_id, :runtime_admission_start_failed}
              )

            _result ->
              :ok
          end
        rescue
          e ->
            send(recipient_pid, {:turn_ended_with_error, session_id, inspect(e)})
        end
    end
  end

  defp collect_process({port, monitor}, session_id, recipient_pid, config, runtime_opts) do
    send(recipient_pid, {:session_started, session_id})
    timeout = RuntimeTimeout.resolve(config, default_ms: @default_timeout)
    limit = OutputLimit.effective(runtime_opts, config)

    wait_for_process(
      port,
      monitor,
      session_id,
      recipient_pid,
      timeout,
      <<>>,
      limit,
      config,
      Cympho.Secrets.Redaction.runtime_secrets(runtime_opts[:runtime_context])
    )
  end

  defp with_command_port(
         command_path,
         args,
         port_opts,
         prompt,
         config,
         session_id,
         runtime_opts,
         fun
       ) do
    if write_prompt_stdin?(config) do
      with_prompt_file(prompt, fn prompt_path ->
        limit = OutputLimit.effective(runtime_opts, config)
        {shell, shell_args} = OutputLimit.wrapped_command(command_path, args, limit, true)

        port_opts =
          port_opts
          |> put_port_args(shell_args)
          |> put_port_env([{"CYMPHO_PROMPT_FILE", prompt_path}])

        port = Port.open({:spawn_executable, String.to_charlist(shell)}, port_opts)
        run_marked_port(port, session_id, runtime_opts, fun)
      end)
    else
      port_opts =
        port_opts
        |> put_port_args(args)
        |> put_port_env([])

      limit = OutputLimit.effective(runtime_opts, config)
      {shell, shell_args} = OutputLimit.wrapped_command(command_path, args, limit)
      port_opts = put_port_args(port_opts, shell_args)
      port = Port.open({:spawn_executable, String.to_charlist(shell)}, port_opts)
      run_marked_port(port, session_id, runtime_opts, fun)
    end
  end

  defp run_marked_port(port, session_id, runtime_opts, fun) do
    case mark_local_process_started(session_id, runtime_opts) do
      :ok ->
        monitor = :erlang.monitor(:port, port)
        run_with_port_cleanup(port, monitor, fun)

      {:error, :runtime_admission_start_failed} = error ->
        Cympho.PortKiller.close_and_await(port, grace_ms: 0)
        error
    end
  end

  # Terminal notifications must never race the subprocess cleanup. This also
  # covers exceptions raised from the receive loop: the `after` completes the
  # Port/OS-child teardown before run_process/7 reports the rescued error.
  defp run_with_port_cleanup(port, monitor, fun) do
    try do
      fun.({port, monitor})
    after
      if Port.info(port) do
        close_port(port, monitor)
      else
        Process.demonitor(monitor, [:flush])
      end
    end
  end

  defp write_prompt_stdin?(config) do
    case config[:prompt_stdin] || config["prompt_stdin"] do
      false -> false
      "false" -> false
      "0" -> false
      _ -> true
    end
  end

  defp resolve_command_path(command) do
    cond do
      String.starts_with?(command, "/") and File.exists?(command) -> command
      true -> System.find_executable(command)
    end
  end

  defp wait_for_process(
         port,
         monitor,
         session_id,
         recipient_pid,
         timeout,
         acc,
         limit,
         config,
         secrets
       )
       when is_integer(timeout) do
    wait_for_process(
      port,
      monitor,
      session_id,
      recipient_pid,
      RunDeadline.new(timeout),
      acc,
      limit,
      config,
      secrets
    )
  end

  defp wait_for_process(
         port,
         monitor,
         session_id,
         recipient_pid,
         %RunDeadline{} = deadline,
         acc,
         limit,
         config,
         secrets
       ) do
    receive do
      {^port, {:data, data}} when byte_size(acc) + byte_size(data) > limit ->
        close_port(port, monitor)

        # The relay stops at limit + 1 bytes, so acc <> data stays bounded; this
        # chunk may complete the usage event.
        output = acc <> data

        tail =
          if LocalSandbox.required?() and LocalSandbox.setup_prefix_pending?(output),
            do: "",
            else: OutputLimit.tail(acc, data)

        send(
          recipient_pid,
          turn_error(session_id, {:output_limit_exceeded, limit, tail}, output, config)
        )

      {^port, {:data, data}} ->
        wait_for_process(
          port,
          monitor,
          session_id,
          recipient_pid,
          RunDeadline.observe(deadline, data, session_id, recipient_pid),
          acc <> data,
          limit,
          config,
          secrets
        )

      {:EXIT, ^port, _reason} ->
        wait_for_process(
          port,
          monitor,
          session_id,
          recipient_pid,
          deadline,
          acc,
          limit,
          config,
          secrets
        )

      {^port, {:exit_status, 0}} ->
        Process.demonitor(monitor, [:flush])
        output = normalize_output_utf8(acc)

        case Cympho.Adapters.ProviderFailure.detect(output, secrets) do
          :ok ->
            case parse_process_output(output, config) do
              {:ok, result} ->
                send(recipient_pid, {:turn_completed, session_id, result})

              {:error, reason} ->
                send(recipient_pid, turn_error(session_id, reason, output, config))
            end

          {:error, reason} ->
            send(recipient_pid, turn_error(session_id, reason, output, config))
        end

      {^port, {:exit_status, code}} ->
        Process.demonitor(monitor, [:flush])

        if LocalSandbox.required?() and LocalSandbox.setup_failure?(acc, code) do
          send(recipient_pid, {:turn_ended_with_error, session_id, :local_isolation_unavailable})
        else
          output = normalize_output_utf8(acc)
          send(recipient_pid, turn_error(session_id, {:exit_code, code, output}, output, config))
        end

      {:cancel_session, ^session_id, reason} ->
        close_port(port, monitor)
        # Output delivered before the cancel was handled may hold usage.
        output = acc <> Cympho.Adapters.CodexAdapter.drain_port_data(port)
        send(recipient_pid, turn_error(session_id, {:cancelled, reason}, output, config))

      {:DOWN, _ref, :process, ^recipient_pid, _reason} ->
        # Owner is gone; nobody to report to and no reason to keep the
        # subprocess writing into a workspace that is about to be re-dispatched.
        close_port(port, monitor)
    after
      RunDeadline.wait_ms(deadline) ->
        # The stall timer resets on every chunk, so a chatty subprocess would
        # otherwise hold its dispatch slot forever.
        case RunDeadline.expired(deadline) do
          nil ->
            wait_for_process(
              port,
              monitor,
              session_id,
              recipient_pid,
              deadline,
              acc,
              limit,
              config,
              secrets
            )

          :max_run ->
            close_port(port, monitor)
            send(recipient_pid, turn_error(session_id, :max_run_timeout, acc, config))

          :stall ->
            close_port(port, monitor)
            send(recipient_pid, turn_error(session_id, :timeout, acc, config))
        end
    end
  end

  defp close_port(port, monitor) when is_port(port) and is_reference(monitor) do
    # The caller waits for confirmed exit below, so an arbitrary grace sleep is
    # neither necessary nor sufficient for ordering.
    Cympho.PortKiller.close_and_await(port, grace_ms: 0)
    Process.demonitor(monitor, [:flush])
  end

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

  def with_prompt_file(prompt, fun) do
    path = Path.join(System.tmp_dir!(), "cympho-prompt-#{System.unique_integer([:positive])}.txt")
    File.write!(path, prompt <> "\n", [:binary])
    File.chmod!(path, 0o600)

    try do
      fun.(path)
    after
      File.rm(path)
    end
  end

  defp put_port_args(opts, args), do: replace_port_option(opts, :args, args)

  defp put_port_env(opts, additions) do
    existing = find_port_option(opts, :env, [])
    additions = Enum.map(additions, fn {key, value} -> {to_charlist(key), to_charlist(value)} end)

    replace_port_option(
      opts,
      :env,
      Cympho.Adapters.CodexAdapter.clean_port_env(existing ++ additions)
    )
  end

  defp find_port_option(opts, key, default) do
    Enum.find_value(opts, default, fn
      {^key, value} -> value
      _ -> nil
    end)
  end

  defp replace_port_option(opts, key, value) do
    opts
    |> Enum.reject(&match?({^key, _}, &1))
    |> Kernel.++([{key, value}])
  end

  defp normalize_output_utf8(output) when is_binary(output) do
    if String.valid?(output) do
      output
    else
      replace_invalid_utf8(output)
    end
  end

  defp replace_invalid_utf8(output) do
    case :unicode.characters_to_binary(output, :utf8, :utf8) do
      valid when is_binary(valid) ->
        valid

      {:error, valid_prefix, rest} ->
        valid_prefix <> @utf8_replacement <> replace_invalid_utf8(drop_invalid_byte(rest))

      {:incomplete, valid_prefix, rest} ->
        valid_prefix <> @utf8_replacement <> replace_invalid_utf8(drop_invalid_byte(rest))
    end
  end

  defp drop_invalid_byte(<<_byte, rest::binary>>), do: rest
  defp drop_invalid_byte(_), do: <<>>

  # The codex preset emits `codex exec --json` events; reuse the Codex
  # adapter's final-message, error and usage normalization for them.
  defp parse_process_output(output, config) do
    if codex_preset?(config),
      do: output |> Cympho.Adapters.CodexAdapter.parse_codex_output() |> explain_no_events(),
      else: {:ok, parse_output(output)}
  end

  # An older codex-cli, or a wrapper that drops `--json` or its stdout, prints
  # text or nothing that decodes to no event. 0.44.0+ is known good, not a
  # verified minimum.
  defp explain_no_events({:error, {:parse_error, raw}} = error) do
    if raw |> String.split("\n") |> Enum.any?(&match?({:ok, _}, Jason.decode(&1))),
      do: error,
      else: no_events_error()
  end

  defp explain_no_events({:error, :no_output}), do: no_events_error()
  defp explain_no_events(result), do: result

  defp no_events_error do
    {:error,
     {:parse_error,
      "codex exec --json produced no JSONL events; " <>
        "use codex-cli 0.44.0+ and make wrappers forward --json"}}
  end

  # Codex-preset failures keep the usage Codex reported before failing.
  defp turn_error(session_id, reason, output, config) do
    if codex_preset?(config),
      do: Cympho.Adapters.CodexAdapter.turn_error(session_id, reason, output),
      else: {:turn_ended_with_error, session_id, reason}
  end

  defp parse_output(output) do
    trimmed = String.trim(output)

    case Jason.decode(trimmed) do
      {:ok, result} when is_map(result) ->
        result

      {:ok, other} ->
        %{output: other, raw: trimmed}

      {:error, _} ->
        parse_json_lines(trimmed)
    end
  end

  defp parse_json_lines(trimmed) do
    entries =
      trimmed
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&Jason.decode/1)

    if entries != [] and Enum.all?(entries, &match?({:ok, _}, &1)) do
      messages = Enum.map(entries, fn {:ok, entry} -> entry end)

      output =
        messages
        |> Enum.map(&message_text/1)
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join("\n")

      %{
        output: if(output == "", do: trimmed, else: output),
        messages: messages,
        raw: trimmed
      }
    else
      %{output: trimmed, raw: trimmed}
    end
  end

  defp message_text(%{"text" => text}) when is_binary(text), do: text
  defp message_text(%{"content" => text}) when is_binary(text), do: text
  defp message_text(%{"message" => text}) when is_binary(text), do: text
  defp message_text(%{"result" => text}) when is_binary(text), do: text
  defp message_text(_), do: nil

  @impl true
  def health_check(config) do
    command = config[:command] || config["command"]

    cond do
      is_nil(command) or command == "" ->
        %{status: :unhealthy, message: "No command configured", checked_at: DateTime.utc_now()}

      LocalSandbox.required?() ->
        sandbox_command_health(command)

      true ->
        # First check if command exists in PATH
        case System.cmd("which", [command], stderr_to_stdout: true) do
          {_, 0} ->
            # Command exists, try running it with --health-check flag
            run_health_check_command(command, config)

          _ ->
            %{
              status: :degraded,
              message: "Command not found in PATH",
              checked_at: DateTime.utc_now()
            }
        end
    end
  end

  defp sandbox_command_health(command) do
    {status, message} =
      case LocalSandbox.missing_prerequisite() do
        nil ->
          case sandbox_command_status(command) do
            :workspace_relative -> {:healthy, "Command unverified until workspace launch"}
            :available -> {:healthy, "Command available (no health check)"}
            :missing -> {:degraded, "Command not found in /usr or a listed tool directory"}
          end

        message ->
          {:degraded, message}
      end

    %{status: status, message: message, checked_at: DateTime.utc_now()}
  end

  defp sandbox_command_status(command) when not is_binary(command), do: :missing

  defp sandbox_command_status("/" <> _ = command) do
    if File.regular?(command), do: :available, else: :missing
  end

  defp sandbox_command_status(command) do
    cond do
      String.contains?(command, "/") -> :workspace_relative
      LocalSandbox.find_executable(command) -> :available
      true -> :missing
    end
  end

  defp run_health_check_command(command, config) do
    args = config[:args] || config["args"] || []
    health_check_args = args ++ ["--health-check"]

    try do
      case System.cmd(command, health_check_args,
             stderr_to_stdout: true,
             cd: config[:cwd] || config["cwd"],
             env: health_check_env()
           ) do
        {_, 0} ->
          %{
            status: :healthy,
            message: "Command available and healthy",
            checked_at: DateTime.utc_now()
          }

        {_output, _code} ->
          # Command doesn't support --health-check, but it exists, so return healthy
          %{
            status: :healthy,
            message: "Command available (no health check)",
            checked_at: DateTime.utc_now()
          }
      end
    rescue
      _ ->
        # If System.cmd fails entirely (e.g., command not executable), still return healthy since we confirmed it exists
        %{
          status: :healthy,
          message: "Command available (no health check)",
          checked_at: DateTime.utc_now()
        }
    end
  end

  # System.cmd's :env only extends the BEAM environment, so unset everything
  # except the host whitelist that build_env/3 gives real runs.
  @doc false
  def health_check_env do
    for {key, _value} <- System.get_env(), key not in ["HOME", "PATH", "USER", "LOGNAME"] do
      {key, nil}
    end
  end

  @impl true
  def config_schema do
    [
      %{
        key: :command,
        type: :string,
        required: true,
        default: nil,
        description: "Command to execute"
      },
      %{
        key: :args,
        type: :list,
        required: false,
        default: [],
        description: "Additional command arguments"
      },
      %{
        key: :cwd,
        type: :string,
        required: false,
        default: nil,
        description: "Working directory"
      },
      %{
        key: :process_preset,
        type: :string,
        required: false,
        default: Cympho.Adapters.RuntimeOptions.process_default_preset(),
        options: Cympho.Adapters.RuntimeOptions.process_preset_options(),
        description: "Known CLI runtime preset"
      },
      %{
        key: :provider,
        type: :string,
        required: false,
        default: nil,
        options: Cympho.Adapters.RuntimeOptions.process_provider_options(),
        description: "Provider family used by the command"
      },
      %{
        key: :model,
        type: :string,
        required: false,
        default: nil,
        description: "Model to forward through args or env when configured"
      },
      %{
        key: :model_arg_template,
        type: :list,
        required: false,
        default: [],
        description: "Argument template, e.g. [\"--model\", \"{{model}}\"]"
      },
      %{
        key: :prompt_arg_template,
        type: :list,
        required: false,
        default: [],
        description: "Argument template for prompt-based CLIs, e.g. [\"-p\", \"{{prompt}}\"]"
      },
      %{
        key: :prompt_stdin,
        type: :boolean,
        required: false,
        default: true,
        description: "Whether to send the generated prompt to stdin after process start"
      },
      %{
        key: :model_env_key,
        type: :string,
        required: false,
        default: nil,
        description: "Environment variable name used to pass the model"
      },
      %{
        key: :timeout,
        type: :integer,
        required: false,
        default: @default_timeout,
        description:
          "Process timeout in milliseconds. Prefer timeout_sec for human-entered values."
      },
      %{
        key: :timeout_sec,
        type: :integer,
        required: false,
        default: div(@default_timeout, 1_000),
        description: "Process timeout in seconds; conflicts with timeout/timeout_ms are rejected."
      },
      %{
        key: :env,
        type: :map,
        required: false,
        default: %{},
        description: "Additional environment variables"
      }
    ]
  end

  @impl true
  def name, do: "Local Process"

  @impl true
  def type, do: :process

  @impl true
  def usage_reporting(config), do: if(codex_preset?(config), do: :tokens, else: :none)

  @impl true
  def available? do
    not LocalSandbox.required?() or is_nil(LocalSandbox.missing_prerequisite())
  end

  @impl true
  def available?(config) do
    command = config[:command] || config["command"]

    cond do
      is_nil(command) or command == "" ->
        false

      LocalSandbox.required?() ->
        is_nil(LocalSandbox.missing_prerequisite()) and
          sandbox_command_status(command) != :missing

      true ->
        # Check if command exists in PATH
        case System.cmd("which", [command], stderr_to_stdout: true) do
          {_, 0} -> true
          _ -> false
        end
    end
  end

  @impl true
  def unavailable_reason(config) do
    case config[:command] || config["command"] do
      command when command in [nil, ""] ->
        "command is required"

      command ->
        if LocalSandbox.required?() do
          LocalSandbox.missing_prerequisite() ||
            "command not found in /usr or a listed tool directory: #{inspect(command)}"
        else
          "command #{inspect(command)} not found in PATH"
        end
    end
  end

  @impl true
  def validate_config(config) do
    with :ok <- validate_command(config["command"] || config[:command]),
         :ok <- validate_args(config["args"] || config[:args]),
         :ok <- validate_cwd(config["cwd"] || config[:cwd]),
         :ok <-
           validate_string(config["process_preset"] || config[:process_preset], "process_preset"),
         :ok <- validate_string(config["provider"] || config[:provider], "provider"),
         :ok <- validate_string(config["model"] || config[:model], "model"),
         :ok <- validate_args(config["model_arg_template"] || config[:model_arg_template]),
         :ok <- validate_args(config["prompt_arg_template"] || config[:prompt_arg_template]),
         :ok <- validate_boolean(config["prompt_stdin"] || config[:prompt_stdin], "prompt_stdin"),
         :ok <-
           validate_string(config["model_env_key"] || config[:model_env_key], "model_env_key"),
         :ok <- validate_timeout(config),
         :ok <- validate_env(config["env"] || config[:env]) do
      :ok
    end
  end

  defp validate_command(nil), do: {:error, "command is required"}
  defp validate_command(""), do: {:error, "command cannot be empty"}
  defp validate_command(cmd) when is_binary(cmd), do: :ok
  defp validate_command(_), do: {:error, "command must be a string"}

  defp validate_args(nil), do: :ok

  defp validate_args(args) when is_list(args) do
    if Enum.all?(args, &is_binary/1) do
      :ok
    else
      {:error, "args must be a list of strings"}
    end
  end

  defp validate_args(_), do: {:error, "args must be a list"}

  defp validate_boolean(nil, _field), do: :ok
  defp validate_boolean(value, _field) when is_boolean(value), do: :ok
  defp validate_boolean("true", _field), do: :ok
  defp validate_boolean("false", _field), do: :ok
  defp validate_boolean(_value, field), do: {:error, "#{field} must be a boolean"}

  defp validate_cwd(nil), do: :ok

  defp validate_cwd(path) when is_binary(path) do
    if File.dir?(path) do
      :ok
    else
      {:error, "cwd must be a valid directory path"}
    end
  end

  defp validate_cwd(_), do: {:error, "cwd must be a string"}

  defp validate_string(nil, _field), do: :ok
  defp validate_string("", _field), do: :ok
  defp validate_string(value, _field) when is_binary(value), do: :ok
  defp validate_string(_value, field), do: {:error, "#{field} must be a string"}

  defp validate_timeout(config),
    do: RuntimeTimeout.validate(config, max_ms: @max_timeout, field: "timeout")

  defp validate_env(nil), do: :ok

  defp validate_env(env) when is_map(env) do
    if Enum.all?(env, fn {k, v} -> is_binary(k) and is_binary(v) end) do
      :ok
    else
      {:error, "env must be a map with string keys and values"}
    end
  end

  defp validate_env(_), do: {:error, "env must be a map"}
end
