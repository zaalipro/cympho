defmodule Cympho.Native.CommandRunner do
  @moduledoc """
  The Native `run_command` tool and its runner process (Requirement 8): each
  command runs in its own runner under `Cympho.TaskSupervisor`, holding a
  `:local_command` admission claim and the run lock, sandboxed on Linux,
  time-limited, with secrets stripped from its env and output. The runner
  always reaps its port before it releases the claim.
  """

  alias Cympho.Adapters.{LocalSandbox, OutputLimit}
  alias Cympho.Native.{Broker, Run}
  alias Cympho.PortKiller
  alias Cympho.RuntimeAdmission
  alias Cympho.Secrets.Redaction
  alias LangChain.Function

  @read_only "The workspace is read-only in planning and ask mode."
  @no_slot "No local command slot became available within 300 seconds; no command was run."
  @lost_slot "The command slot was lost before the command started; it was stopped."
  @slot_gone "The command slot was lost; the command was stopped."
  @no_sandbox "The command sandbox is unavailable on this server."
  @not_checkout "The issue workspace is not this issue's managed checkout; no command was run."
  @revoked "The run was stopped; no command was run."
  @stopped "The run was stopped; the command was stopped."
  @runner_died "The command runner stopped unexpectedly."
  @no_admission "Command admission is unavailable; no command was run."
  @ceiling 8_000_000
  @dropped_env ~w(HOME PATH USER LOGNAME CYMPHO_PROMPT_FILE)

  @spec tool(String.t()) :: Function.t()
  def tool(server_id) do
    Function.new!(%{
      name: "run_command",
      description:
        "Run a bash command in the issue workspace (tests, builds, git). Output and exit code are returned.",
      parameters_schema: %{
        "type" => "object",
        "properties" => %{
          "command" => %{
            "type" => "string",
            "description" => "Command line, run with bash -c and an empty stdin."
          },
          "timeout_sec" => %{
            "type" => "integer",
            "description" =>
              "Seconds before the command is stopped (default and maximum: the company command limit)."
          }
        },
        "required" => ["command"]
      },
      async: true,
      function: fn args, _context -> Broker.with_run(server_id, &run(&1, args, []), @revoked) end
    })
  end

  @spec command_env(Run.t()) :: %{String.t() => String.t()}
  def command_env(%Run{} = run) do
    dropped = (run.secret_keys || []) ++ @dropped_env
    secrets = run.secrets || []

    run.env
    |> Enum.reject(fn {key, value} ->
      key in dropped or value == "" or value in secrets or
        Redaction.secret_values(%{key => value}) != []
    end)
    |> Map.new()
  end

  @spec format_output(
          %{
            head: binary(),
            tail: binary(),
            total: non_neg_integer(),
            whole?: boolean(),
            flooded?: boolean()
          },
          pos_integer(),
          [String.t()]
        ) :: String.t()
  def format_output(out, c, secrets) do
    first = div(c, 2)
    last = c - first

    body =
      if out.whole? do
        text = safe_text(out.head, secrets)
        length = String.length(text)

        if length > c do
          String.slice(text, 0, first) <>
            "\n[... #{length - c} characters omitted ...]\n" <> last_chars(text, last)
        else
          text
        end
      else
        head =
          out.head |> drop_last_partial_line() |> safe_text(secrets) |> String.slice(0, first)

        tail = out.tail |> drop_first_partial_line() |> safe_text(secrets) |> last_chars(last)
        head <> "\n[... output truncated; #{out.total} bytes in total ...]\n" <> tail
      end

    if out.flooded?, do: body <> "\n[output stopped at #{@ceiling} bytes]", else: body
  end

  @spec run(Run.t(), map(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def run(%Run{} = run, args, opts) do
    command = Map.get(args, "command")
    # A present timeout_sec (null included) must be a positive integer.
    timeout_sec = Map.get(args, "timeout_sec")

    cond do
      not is_binary(command) ->
        {:error, "command must be a string."}

      Map.has_key?(args, "timeout_sec") and not (is_integer(timeout_sec) and timeout_sec > 0) ->
        {:error, "timeout_sec must be a positive integer."}

      run.read_only? ->
        {:error, @read_only}

      String.trim(command) == "" ->
        {:error, "command must not be empty."}

      true ->
        limit = run.defaults.command_timeout_sec
        start_runner(run, command, min(timeout_sec || limit, limit), opts)
    end
  end

  defp start_runner(run, command, timeout, opts) do
    caller = self()
    reply = make_ref()

    case Task.Supervisor.start_child(Cympho.TaskSupervisor, fn ->
           runner(run, command, timeout, opts, caller, reply)
         end) do
      {:ok, pid} ->
        monitor = Process.monitor(pid)

        receive do
          {^reply, result} ->
            Process.demonitor(monitor, [:flush])
            result

          {:DOWN, ^monitor, :process, _pid, _reason} ->
            {:error, @runner_died}
        end

      _error ->
        {:error, @runner_died}
    end
  end

  defp runner(run, command, timeout, opts, caller, reply) do
    id = Run.server_id(run)

    ctx = %{
      run: run,
      id: id,
      command: command,
      timeout: timeout,
      admission_wait_ms: Keyword.get(opts, :admission_wait_ms, 300_000),
      ack_timeout_ms: Keyword.get(opts, :ack_timeout_ms, 5_000),
      retry_ms: Keyword.get(opts, :retry_ms, 1_000),
      sandbox?: Keyword.get(opts, :sandbox?, run.sandbox?),
      os_type: Keyword.get(opts, :os_type, :os.type()),
      app_env: Keyword.get(opts, :app_env, Application.get_env(:cympho, :env)),
      task_ref: Process.monitor(caller),
      broker_ref: Process.monitor(Broker),
      admission_pid: nil,
      admission_ref: nil,
      token: nil
    }

    result =
      try do
        # The worker's own table lists runners too, so it can wait for them
        # even when the Broker (and its runner list) is gone.
        with true <- track_runner(run),
             :ok <- Broker.add_runner(id, run.owner, self()) do
          acquire(ctx, nil)
        else
          _ -> {:error, @revoked}
        end
      after
        remove_runner(run, id)
      end

    send(caller, {reply, result})
  end

  defp track_runner(run) do
    :ets.insert(run.helpers, {{:runner, self()}, true})
  rescue
    ArgumentError -> false
  end

  defp remove_runner(run, id) do
    untrack_runner(run)
    Broker.remove_runner(id, self())
  catch
    :exit, _reason -> :ok
  end

  defp untrack_runner(run) do
    :ets.delete(run.helpers, {:runner, self()})
  rescue
    ArgumentError -> true
  end

  # The run lock comes first and a claim is held only under it, so a command
  # waiting for its own run's lock never holds a slot others could use.
  defp acquire(ctx, wait_until) do
    with :ok <- await_lock(ctx) do
      # The admission wait counts only slot waiting, from the first lock.
      wait_until = wait_until || now() + ctx.admission_wait_ms

      result =
        try do
          case RuntimeAdmission.checkout_command(ctx.run.admission) do
            {:ok, token} -> claimed(ctx, token, wait_until)
            # A timed-out call can still be granted later; ending the runner lets the admission monitor drop that claim.
            {:error, :admission_unavailable} -> {:error, @no_admission}
            {:error, _reason} -> :refused
          end
        after
          Run.unlock(ctx.run)
        end

      if result == :refused, do: retry(ctx, wait_until), else: result
    end
  end

  defp claimed(ctx, token, wait_until) do
    if now() > wait_until do
      {:error, @no_slot}
    else
      case GenServer.whereis(ctx.run.admission) do
        pid when is_pid(pid) ->
          checked_launch(%{
            ctx
            | token: token,
              admission_pid: pid,
              admission_ref: Process.monitor(pid)
          })

        _gone ->
          {:error, @slot_gone}
      end
    end
  after
    RuntimeAdmission.release(token, ctx.run.admission)
  end

  defp retry(ctx, wait_until) do
    remaining = wait_until - now()

    if remaining <= 0 do
      {:error, @no_slot}
    else
      receive do
        {:native_stop, _id} -> {:error, @revoked}
        {:DOWN, ref, :process, _, _} when ref == ctx.task_ref -> {:error, @revoked}
        {:DOWN, ref, :process, _, _} when ref == ctx.broker_ref -> {:error, @revoked}
      after
        min(ctx.retry_ms, remaining) -> acquire(ctx, wait_until)
      end
    end
  end

  defp await_lock(ctx) do
    if Run.try_lock(ctx.run) do
      :ok
    else
      receive do
        {:native_stop, _id} -> {:error, @revoked}
        {:DOWN, ref, :process, _, _} when ref == ctx.task_ref -> {:error, @revoked}
        {:DOWN, ref, :process, _, _} when ref == ctx.broker_ref -> {:error, @revoked}
      after
        50 -> await_lock(ctx)
      end
    end
  end

  defp checked_launch(ctx) do
    with :ok <- launch_check(ctx), do: launch(ctx)
  end

  # Runs under the lock before preparation and again just before Port.open/2:
  # a queued stop or DOWN, a revoked owner, an expired run, a lost admission
  # slot or a changed checkout each cancel the launch.
  defp launch_check(%{run: run} = ctx) do
    owner = run.owner

    receive do
      {:native_stop, _id} -> {:error, @revoked}
      {:DOWN, ref, :process, _, _} when ref == ctx.task_ref -> {:error, @revoked}
      {:DOWN, ref, :process, _, _} when ref == ctx.broker_ref -> {:error, @revoked}
      {:DOWN, ref, :process, _, _} when ref == ctx.admission_ref -> {:error, @slot_gone}
    after
      0 ->
        cond do
          not match?({:ok, %Run{owner: ^owner}}, Broker.active(ctx.id)) or
              Run.remaining_ms(run) <= 0 ->
            {:error, @revoked}

          not Process.alive?(ctx.admission_pid) ->
            {:error, @slot_gone}

          not Run.checkout_ok?(run) ->
            {:error, @not_checkout}

          true ->
            :ok
        end
    end
  end

  defp launch(%{sandbox?: true, run: run} = ctx) do
    request = %{
      command: "bash",
      operator_command?: false,
      args: ["-c", ctx.command],
      workspace: run.workspace,
      read_only?: false,
      env: command_env(run),
      stdin: {:prompt, ""},
      provider_file?: false,
      home: :disposable,
      output_limit: @ceiling
    }

    case LocalSandbox.prepare(request) do
      {:ok, launch} ->
        try do
          open_and_collect(ctx, launch.executable,
            args: launch.args,
            env: launch.env,
            cd: launch.cd
          )
        after
          LocalSandbox.cleanup(launch)
        end

      _error ->
        {:error, @no_sandbox}
    end
  end

  defp launch(%{run: run} = ctx) do
    if ctx.os_type == {:unix, :darwin} and ctx.app_env in [:dev, :test] do
      {exe, args} =
        OutputLimit.wrapped_command(
          System.find_executable("bash") || "/bin/bash",
          ["-c", "exec </dev/null; exec bash -c \"$1\"", "bash", ctx.command],
          @ceiling
        )

      env =
        Cympho.Adapters.CodexAdapter.clean_port_env(
          Map.merge(command_env(run), %{
            "PATH" => System.get_env("PATH") || "/usr/bin:/bin",
            "HOME" => run.workspace
          })
        )

      open_and_collect(ctx, exe, args: args, env: env, cd: run.workspace)
    else
      {:error, @no_sandbox}
    end
  end

  defp open_and_collect(ctx, exe, port_opts) do
    with :ok <- launch_check(ctx), do: open_port(ctx, exe, port_opts)
  end

  defp open_port(ctx, exe, port_opts) do
    # The command's time starts when its OS process does.
    deadline = now() + ctx.timeout * 1000

    port =
      Port.open(
        {:spawn_executable, exe},
        [:binary, :exit_status, :use_stdio, :stderr_to_stdout | port_opts]
      )

    Process.put(:native_port, port)

    out = %{head: "", tail: "", total: 0, whole?: true, flooded?: false}

    try do
      ack =
        RuntimeAdmission.local_process_started(
          ctx.token,
          ctx.run.admission,
          min(ctx.ack_timeout_ms, max(deadline - now(), 1))
        )

      cond do
        ack == :ok -> collect(ctx, port, deadline, out)
        now() >= deadline -> timed_out(ctx, port, out)
        true -> lost_slot(port)
      end
    after
      case Process.get(:native_port) do
        port when is_port(port) -> reap(port)
        _done -> :ok
      end
    end
  end

  defp lost_slot(port) do
    reap(port)
    {:error, @lost_slot}
  end

  defp collect(%{run: run} = ctx, port, deadline, out) do
    c = run.defaults.command_output_chars

    # Checked before each receive so queued output cannot postpone the timeout.
    if now() >= deadline,
      do: timed_out(ctx, port, out),
      else: receive_output(ctx, port, deadline, out, c)
  end

  defp timed_out(%{run: run} = ctx, port, out) do
    reap(port)

    {:error,
     "Command timed out after #{ctx.timeout} seconds. Partial output follows.\n" <>
       format_output(out, run.defaults.command_output_chars, run.secrets)}
  end

  defp receive_output(%{run: run} = ctx, port, deadline, out, c) do
    receive do
      {^port, {:data, data}} ->
        if out.total + byte_size(data) > @ceiling do
          out = %{add(out, binary_part(data, 0, @ceiling - out.total), c) | flooded?: true}
          reap(port)

          {:error,
           "Command stopped: its output passed #{@ceiling} bytes. Partial output follows.\n" <>
             format_output(out, c, run.secrets)}
        else
          collect(ctx, port, deadline, add(out, data, c))
        end

      {^port, {:exit_status, code}} ->
        if ctx.sandbox? and LocalSandbox.setup_failure?(out.head, code) do
          {:error, @no_sandbox}
        else
          {:ok, "Exit code: #{code}\n" <> format_output(out, c, run.secrets)}
        end

      {:native_stop, _id} ->
        reap(port)
        {:error, @stopped}

      {:DOWN, ref, :process, _, _} when ref == ctx.task_ref ->
        reap(port)
        {:error, @stopped}

      {:DOWN, ref, :process, _, _} when ref == ctx.broker_ref ->
        reap(port)
        {:error, @stopped}

      {:DOWN, ref, :process, _, _} when ref == ctx.admission_ref ->
        reap(port)
        {:error, @slot_gone}
    after
      max(deadline - now(), 0) -> timed_out(ctx, port, out)
    end
  end

  defp add(out, data, c) do
    total = out.total + byte_size(data)

    cond do
      out.whole? and total <= 8 * c ->
        %{out | head: out.head <> data, total: total}

      out.whole? ->
        joined = out.head <> data

        %{
          out
          | head: binary_part(joined, 0, 4 * c),
            tail: last_bytes(joined, 4 * c),
            total: total,
            whole?: false
        }

      true ->
        %{out | tail: last_bytes(out.tail <> data, 4 * c), total: total}
    end
  end

  defp reap(port) do
    PortKiller.close_and_await(port)
    Process.put(:native_port, nil)
    :ok
  end

  defp safe_text(raw, secrets),
    do: raw |> String.replace_invalid() |> Redaction.redact_term(secrets)

  defp last_chars(text, n) do
    String.slice(text, max(String.length(text) - n, 0), n)
  end

  defp last_bytes(bin, n) when byte_size(bin) <= n, do: bin
  defp last_bytes(bin, n), do: binary_part(bin, byte_size(bin) - n, n)

  defp drop_last_partial_line(head) do
    case :binary.matches(head, "\n") do
      [] -> ""
      matches -> binary_part(head, 0, elem(List.last(matches), 0) + 1)
    end
  end

  defp drop_first_partial_line(tail) do
    case :binary.match(tail, "\n") do
      :nomatch -> ""
      {pos, 1} -> binary_part(tail, pos + 1, byte_size(tail) - pos - 1)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
