defmodule Cympho.Release do
  @moduledoc """
  Release tasks that run without Mix in a built release.

  Invoke from the deployed release, e.g.:

      bin/cympho eval "Cympho.Release.migrate"
  """

  alias Cympho.Adapters.{Bubblewrap, CodexAdapter, LocalSandbox}

  @app :cympho

  # Migrations run against a database the previous release is still serving, so
  # `with_repo/3` would otherwise open a second full-sized pool (POOL_SIZE, 25
  # in production) alongside the live one. On a Postgres cluster shared with
  # other applications that is enough to exhaust max_connections and fail the
  # deploy. Migrations are single-connection work; two is ample.
  @migration_pool_size 2

  @isolation_timeout_ms 5_000
  @isolation_output_limit 4_096
  @isolation_expected ["fds=0 1 2", "run=from-run-options", "provider=from-provider-file"]

  # Runs inside the sandbox. Absolute tool paths keep configured tool roots out
  # of the check. The inner shell lists the outer shell's descriptors, so the
  # listing opens nothing in the process it inspects.
  @isolation_payload ~S"""
  /usr/bin/sh -c 'echo "fds=$(echo $(/usr/bin/ls -1 "/proc/$1/fd"))"' listing "$$"
  echo "run=$CYMPHO_ISOLATION_CHECK_RUN"
  echo "provider=$ANTHROPIC_ISOLATION_CHECK"
  echo "init=$(/usr/bin/tr '\000' '\n' < /proc/1/cmdline | /usr/bin/head -n 1)"
  echo "pidns=$(/usr/bin/readlink "/proc/$$/ns/pid")"
  """

  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true),
          pool_size: @migration_pool_size
        )
    end
  end

  def rollback(repo, version) do
    load_app()

    {:ok, _, _} =
      Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version),
        pool_size: @migration_pool_size
      )
  end

  @doc """
  Checks that this release can start local agent CLIs inside the Linux sandbox.

  Meant for `bin/cympho eval`, which applies runtime configuration without
  starting the application. Does no database, provider or network work. Prints
  one fixed status line per check and raises if any check fails. Outside Linux
  there is nothing to check.

  A web-only release instead checks that local agents are really off and then
  prints only `local agents: disabled`.
  """
  def check_local_cli_isolation! do
    load_app()

    cond do
      Application.get_env(@app, :web_only?) == true ->
        if local_agents_off?(),
          do: IO.puts("local agents: disabled"),
          else: raise("web-only release has local agent work switched on")

      LocalSandbox.required?() ->
        check_local_sandbox!()

      true ->
        IO.puts("local isolation: not required on this system")
        :ok
    end
  end

  @web_only_off ~w(dispatcher_recover_on_boot? start_health_checker? start_heartbeat_watchdog?
                   start_backlog_planner? start_oversight_patrol? start_scheduler?
                   schedule_routine_triggers? llm_router_enabled?
                   goal_run_activation_enabled?)a

  # Every setting the web-only build switches off, read back as the release
  # will start, plus the launcher lookup every local CLI start goes through.
  defp local_agents_off? do
    heartbeat = Application.get_env(@app, :agent_heartbeat, [])

    not Cympho.Orchestrator.Dispatcher.enabled?() and
      Enum.all?(@web_only_off, &(Application.get_env(@app, &1) == false)) and
      Keyword.keyword?(heartbeat) and Keyword.get(heartbeat, :delegate_to_dispatcher) == true and
      is_nil(Bubblewrap.binary())
  end

  defp check_local_sandbox! do
    statuses = [{"launcher", launcher_status()} | directory_statuses()]
    for {name, status} <- statuses, do: IO.puts("local isolation #{name}: #{status}")

    if Enum.all?(statuses, &passed?/1),
      do: :ok,
      else: raise("local isolation check failed")
  end

  defp passed?({"claude command", "not installed"}), do: true
  defp passed?({_name, status}), do: status == "ok"

  defp launcher_status do
    cond do
      LocalSandbox.missing_prerequisite() -> "bubblewrap not found"
      LocalSandbox.self_test(@isolation_timeout_ms) == :ok -> "ok"
      true -> "failed"
    end
  end

  defp directory_statuses do
    case check_directory() do
      {:ok, dir} ->
        try do
          {descriptors, process_view} = launch_statuses(dir)

          [
            {"descriptors", descriptors},
            {"process view", process_view},
            {"claude command", claude_command_status(Path.join(dir, "work"))}
          ]
        after
          File.rm_rf(dir)
        end

      :error ->
        [{"descriptors", "failed"}, {"process view", "failed"}, {"claude command", "failed"}]
    end
  end

  # Holds the check's workspace and a synthetic provider file, so the check
  # never reads the service's own provider file. The temporary root is
  # resolved to a real absolute path first, so the directory stays reachable
  # from a shell running in another directory.
  defp check_directory do
    name =
      "cympho-isolation-check-" <>
        Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    with tmp when is_binary(tmp) <- System.tmp_dir(),
         {:ok, tmp} <- Bubblewrap.realpath(Path.absname(tmp)),
         dir = Path.join(tmp, name),
         :ok <- make_private_directory(dir) do
      with :ok <- File.mkdir(Path.join(dir, "work")),
           :ok <-
             File.write(Path.join(dir, ".cld"), "ANTHROPIC_ISOLATION_CHECK=from-provider-file\n") do
        {:ok, dir}
      else
        _error ->
          File.rm_rf(dir)
          :error
      end
    else
      _error -> :error
    end
  end

  # Private from the moment it exists: the directory later supplies a file
  # that a host shell reads, so it must not be writable by anyone else first.
  defp make_private_directory(path) do
    case System.cmd("/bin/mkdir", ["-m", "700", "--", path], stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {_output, _status} -> {:error, :mkdir_failed}
    end
  rescue
    ErlangError -> {:error, :mkdir_failed}
  end

  defp launch_statuses(dir) do
    bwrap = Bubblewrap.binary()

    request = %{
      command: "/usr/bin/sh",
      args: ["-c", @isolation_payload],
      workspace: Path.join(dir, "work"),
      read_only?: true,
      env: %{
        "CYMPHO_ISOLATION_CHECK_RUN" => "from-run-options",
        "ANTHROPIC_ISOLATION_CHECK" => "from-run-options"
      },
      stdin: {:prompt, "\n"},
      provider_file?: true,
      home: :disposable,
      output_limit: @isolation_output_limit,
      operator_command?: false
    }

    with true <- is_binary(bwrap), {:ok, launch} <- LocalSandbox.prepare(request) do
      try do
        # The provider descriptor sources "$HOME/.cld" on the host; point it at
        # the synthetic file. A one-off eval has no owner process to watch.
        env = List.keystore(launch.env, ~c"HOME", 0, {~c"HOME", String.to_charlist(dir)})
        deadline = System.monotonic_time(:millisecond) + @isolation_timeout_ms

        case CodexAdapter.probe_port(
               %{launch | env: env},
               deadline,
               make_ref(),
               @isolation_output_limit
             ) do
          {:ok, output, 0} ->
            {descriptors, view} = output |> String.split("\n", trim: true) |> Enum.split(3)

            {check_status(descriptors == @isolation_expected),
             check_status(own_process_view?(view, bwrap))}

          _other ->
            {"failed", "failed"}
        end
      after
        LocalSandbox.cleanup(launch)
      end
    else
      _error -> {"failed", "failed"}
    end
  end

  # Process 1 of the sandbox's /proc is the launcher's bubblewrap, and the
  # command's PID namespace is not this VM's.
  defp own_process_view?(["init=" <> init, "pidns=" <> inside], bwrap) do
    case File.read_link("/proc/#{System.pid()}/ns/pid") do
      {:ok, host} ->
        init == Path.absname(bwrap) and inside =~ ~r/^pid:\[\d+\]$/ and inside != host

      {:error, _reason} ->
        false
    end
  end

  defp own_process_view?(_lines, _bwrap), do: false

  defp claude_command_status(workspace) do
    # The command a Claude run starts when its agent names none: the same
    # sources in the same order, untrimmed.
    command =
      Application.get_env(:cympho, :claude_code_command) ||
        System.get_env("CYMPHO_CLAUDE_COMMAND") || "claude"

    case server_command(command) do
      :absent -> "not installed"
      {:ok, command} -> command_status(command, workspace)
      :error -> "failed"
    end
  end

  # Absent means the service cannot see the command at all. A relative path
  # with a directory part is resolved inside each issue's checkout, so this
  # check cannot vouch for it.
  defp server_command(command) when is_binary(command) and command != "" do
    cond do
      String.contains?(command, <<0>>) ->
        :error

      Path.type(command) == :absolute ->
        if File.lstat(command) == {:error, :enoent}, do: :absent, else: {:ok, command}

      String.contains?(command, "/") ->
        :error

      path = System.find_executable(command) ->
        {:ok, Path.absname(path)}

      LocalSandbox.find_executable(command) ->
        {:ok, command}

      true ->
        :absent
    end
  end

  defp server_command(_command), do: :error

  # prepare/1 applies the launcher's path rules and builds its mount plan; the
  # command is never started.
  defp command_status(command, workspace) do
    request = %{
      command: command,
      operator_command?: true,
      args: [],
      workspace: workspace,
      read_only?: true,
      env: %{},
      stdin: :port,
      provider_file?: true,
      home: :disposable,
      output_limit: @isolation_output_limit
    }

    case LocalSandbox.prepare(request) do
      {:ok, launch} ->
        LocalSandbox.cleanup(launch)
        "ok"

      {:error, _reason} ->
        "failed"
    end
  end

  defp check_status(true), do: "ok"
  defp check_status(false), do: "failed"

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    Application.load(@app)
  end
end
