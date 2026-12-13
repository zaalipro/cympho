defmodule Cympho.Adapters.LocalSandbox do
  @moduledoc false

  require Logger

  alias Cympho.Adapters.{Bubblewrap, OutputLimit}
  alias Cympho.PortKiller

  @root_key {__MODULE__, :private_root}
  @unavailable {:error, :local_isolation_unavailable}
  @prefix "bwrap: "
  @identity_names ~w(USER LOGNAME)
  @reserved ~w(HOME PATH USER LOGNAME TMPDIR)
  @sandbox_path ~w(/usr/local/bin /usr/bin /bin)

  @script_start ~S"""
  bwrap=$1 run_args=$2 prompt_file=$3 relay_argc=$4
  shift 4
  relay_argv=("${@:1:relay_argc}")
  shift "$relay_argc"
  """
  @provider_descriptors ~S"""
  exec 4< <(
    { source "$HOME/.cld" >/dev/null || :
      set +x
      for name in "${!ANTHROPIC_@}" "${!CLAUDE_@}" "${!DISABLE_@}"; do
        builtin printf '%s\0' --setenv "$name" "${!name}"
      done
    } 2>/dev/null
  ) 3<"$run_args"
  """
  @run_descriptor ~S"""
  exec 3<"$run_args"
  """
  @bwrap_command ~S"""
                 "$bwrap" --die-with-parent --new-session --unshare-user --unshare-ipc \
                   --unshare-pid --unshare-uts --unshare-cgroup-try --share-net --cap-drop ALL \
                   --clearenv --args 3
                 """
                 |> String.trim_trailing("\n")
  @script_end ~S"""
  statuses=("${PIPESTATUS[@]}")
  if [ "${statuses[1]}" -ne 0 ]; then exit "${statuses[1]}"; fi
  exit "${statuses[0]}"
  """

  def required?, do: :os.type() == {:unix, :linux}

  def missing_prerequisite do
    if required?(), do: missing_prerequisite(true, Bubblewrap.binary())
  end

  def missing_prerequisite(true, nil),
    do: "bubblewrap binary not found; local agent runs require OS-level containment"

  def missing_prerequisite(_required?, _bwrap), do: nil

  def find_executable(name) when is_binary(name) and name != "" do
    unless String.contains?(name, ["/", <<0>>]) do
      # Health checks only inspect files; launch validates and resolves the mounts.
      tool_path =
        for root <- Application.get_env(:cympho, :local_sandbox_tool_roots, []),
            Path.type(root) == :absolute,
            match?({:ok, %File.Stat{type: :directory}}, File.lstat(root)),
            do: tool_bin(root)

      path = Enum.join(tool_path ++ @sandbox_path, ":")

      case :os.find_executable(String.to_charlist(name), String.to_charlist(path)) do
        false -> nil
        executable -> List.to_string(executable)
      end
    end
  end

  def find_executable(_name), do: nil

  def prepare(request), do: prepare(request, Bubblewrap.binary())

  def prepare(request, bwrap) do
    with true <- is_binary(bwrap) and File.regular?(bwrap),
         bash when is_binary(bash) <- Enum.find(["/usr/bin/bash", "/bin/bash"], &File.regular?/1),
         relay when is_list(relay) <- OutputLimit.relay_argv(request.output_limit + 1),
         {:ok, root} <- private_root(),
         {:ok, roots} <- tool_roots(root),
         {:ok, workspace} <- workspace(request.workspace, root, roots),
         path = Enum.map(roots, &tool_bin/1) ++ @sandbox_path,
         {:ok, command, command_bind} <- command(request, workspace, roots, path, root),
         env = System.get_env(),
         {:ok, options} <- options(request.env, path, env),
         {:ok, home} <- scoped_home(root, request.home),
         {:ok, runs} <- ensure_directory(root, "runs"),
         {:ok, run_dir} <- new_directory(runs, "run") do
      case run_files(run_dir, home, options, request.stdin) do
        {:ok, home, options_file, prompt_file} ->
          args = [
            "-c",
            script(request.provider_file?, request.stdin),
            "cympho-local-sandbox",
            Path.absname(bwrap),
            options_file,
            prompt_file,
            Integer.to_string(length(relay))
          ]

          mounts = mount_args(home, roots, command_bind, workspace, request.read_only?)

          args =
            args ++
              List.update_at(relay, 0, &Path.absname/1) ++
              mounts ++
              ["--chdir", workspace, "--", command | request.args]

          {:ok, %{executable: bash, args: args, env: port_env(env), cd: "/", run_dir: run_dir}}

        @unavailable ->
          cleanup(%{run_dir: run_dir})
          @unavailable
      end
    else
      {:error, _reason} = error -> error
      _missing_prerequisite -> @unavailable
    end
  end

  # The caller reaps the port before removing its files.
  def cleanup(%{run_dir: run_dir}) do
    if match?({:ok, %File.Stat{type: :directory}}, File.lstat(run_dir)) do
      System.cmd("/bin/chmod", ["-R", "u+rwX", run_dir], stderr_to_stdout: true)
    end

    System.cmd("/bin/rm", ["-rf", run_dir], stderr_to_stdout: true)

    if match?({:ok, _}, File.lstat(run_dir)) do
      Logger.warning("local sandbox run directory remains",
        component: "local_sandbox",
        path: Path.basename(run_dir)
      )
    end

    :ok
  end

  def self_test(timeout_ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    with {:ok, tmp} <- temporary_directory(),
         {:ok, workspace} <- new_directory(tmp, "cympho-local-check") do
      try do
        request = %{
          command: "/usr/bin/true",
          args: [],
          workspace: workspace,
          read_only?: false,
          env: %{},
          stdin: :port,
          provider_file?: false,
          home: :disposable,
          output_limit: 1_024,
          operator_command?: false
        }

        case prepare(request) do
          {:ok, launch} ->
            try do
              if System.monotonic_time(:millisecond) < deadline do
                check_launch(launch, deadline)
              else
                @unavailable
              end
            after
              cleanup(launch)
            end

          {:error, _reason} ->
            @unavailable
        end
      after
        File.rm_rf(workspace)
      end
    else
      _error -> @unavailable
    end
  end

  def setup_failure?(output, exit_status),
    do: exit_status != 0 and String.starts_with?(output, @prefix)

  def setup_prefix_pending?(buffer),
    do: String.starts_with?(buffer, @prefix) or String.starts_with?(@prefix, buffer)

  def refusal_message(:local_isolation_unavailable), do: "Local agent isolation is unavailable."

  def refusal_message(:local_workspace_unavailable),
    do: "The local agent workspace is unavailable."

  def refusal_message(:local_command_unavailable), do: "The local agent command is unavailable."
  def refusal_message(:invalid_environment), do: "The local agent environment is invalid."

  defp script(provider?, stdin) do
    descriptors = if provider?, do: @provider_descriptors, else: @run_descriptor
    provider_args = if provider?, do: " --args 4", else: ""
    prompt_input = if stdin == :port, do: "", else: ~S( <"$prompt_file")
    close_provider = if provider?, do: " 4<&-", else: ""

    @script_start <>
      descriptors <>
      @bwrap_command <>
      provider_args <>
      ~S( "$@") <>
      prompt_input <>
      ~S( 2>&1 | "${relay_argv[@]}" 3<&-) <>
      close_provider <> "\n" <> @script_end
  end

  defp port_env(env) do
    allowed = env |> Map.take(["HOME" | @identity_names]) |> Map.put("PATH", "/usr/bin:/bin")

    removals =
      for key <- Map.keys(env),
          not Map.has_key?(allowed, key),
          do: {String.to_charlist(key), false}

    removals ++
      Enum.map(allowed, fn {key, value} ->
        {String.to_charlist(key), String.to_charlist(value)}
      end)
  end

  defp options(env, path, host_env) do
    if Enum.all?(env, &valid_variable?/1) do
      run =
        for {name, value} <- env,
            value != nil and name not in @reserved and not String.starts_with?(name, "XDG_"),
            do: option(name, value)

      trusted = [option("HOME", "/home/cympho"), option("PATH", Enum.join(path, ":"))]
      identity = for name <- @identity_names, value = host_env[name], do: option(name, value)
      {:ok, [run, trusted, identity]}
    else
      {:error, :invalid_environment}
    end
  end

  defp valid_variable?({name, value}) do
    is_binary(name) and name != "" and not String.contains?(name, ["=", <<0>>]) and
      (is_nil(value) or (is_binary(value) and not String.contains?(value, <<0>>)))
  end

  defp option(name, value), do: ["--setenv", 0, name, 0, value, 0]

  def remembered_root, do: :persistent_term.get(@root_key, nil)

  defp private_root do
    case remembered_root() do
      nil -> :global.trans({@root_key, self()}, &init_root/0, [node()])
      root -> {:ok, root}
    end
  end

  defp init_root do
    case remembered_root() do
      nil ->
        with {:ok, tmp} <- temporary_directory(),
             false <- Enum.any?(system_mount_paths(), &inside?(tmp, &1)),
             {:ok, root} <- new_directory(tmp, "cympho-local") do
          :persistent_term.put(@root_key, root)
          {:ok, root}
        else
          _error -> @unavailable
        end

      root ->
        {:ok, root}
    end
  end

  defp temporary_directory do
    case System.tmp_dir() do
      nil -> @unavailable
      path -> Bubblewrap.realpath(Path.absname(path))
    end
  end

  defp new_directory(parent, prefix) do
    path =
      Path.join(
        parent,
        prefix <> "-" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      )

    case System.cmd("/bin/mkdir", ["-m", "700", "--", path], stderr_to_stdout: true) do
      {_, 0} -> {:ok, path}
      _error -> @unavailable
    end
  rescue
    ErlangError -> @unavailable
  end

  defp ensure_directory(parent, name) do
    path = Path.join(parent, name)

    with result when result in [:ok, {:error, :eexist}] <- File.mkdir(path),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(path) do
      {:ok, path}
    else
      _error -> @unavailable
    end
  end

  defp scoped_home(_root, :disposable), do: {:ok, nil}

  defp scoped_home(root, {:scoped, company, agent, issue}) do
    if Enum.all?([company, agent, issue], &uuid?/1) do
      with_scoped_lock(company, agent, issue, fn ->
        with {:ok, homes} <- ensure_directory(root, "homes"),
             {:ok, company} <- ensure_directory(homes, company),
             {:ok, agent} <- ensure_directory(company, agent) do
          ensure_directory(agent, issue)
        end
      end)
    else
      @unavailable
    end
  end

  @doc false
  # A scoped launch selects its home under this host-local lock, after its
  # worker has registered, and Cympho.Monitor.Home deletes saved files under the
  # same lock after checking that the issue has no worker.
  def with_scoped_lock(company, agent, issue, fun) when is_function(fun, 0),
    do: :global.trans({{__MODULE__, :scoped_home, company, agent, issue}, self()}, fun, [node()])

  defp uuid?(id) when is_binary(id) and byte_size(id) == 36,
    do: match?({:ok, _}, Ecto.UUID.cast(id))

  defp uuid?(_id), do: false

  defp run_files(run_dir, home, options, stdin) do
    with {:ok, home} <- if(home, do: {:ok, home}, else: ensure_directory(run_dir, "home")),
         {:ok, options_file} <- write_private(run_dir, "options", options),
         {:ok, prompt_file} <- prompt_file(run_dir, stdin) do
      {:ok, home, options_file, prompt_file}
    end
  end

  defp prompt_file(_dir, :port), do: {:ok, ""}
  defp prompt_file(dir, {:prompt, bytes}), do: write_private(dir, "prompt", bytes)

  defp write_private(dir, name, bytes) do
    path = Path.join(dir, name)

    result =
      File.open(path, [:write, :binary, :exclusive], fn file ->
        with :ok <- File.chmod(path, 0o600), do: IO.binwrite(file, bytes)
      end)

    if result == {:ok, :ok}, do: {:ok, path}, else: @unavailable
  end

  defp workspace(path, root, tool_roots) do
    with {:ok, path} <- real_directory(path),
         false <-
           Enum.any?([root, "/proc", "/dev", "/home/cympho" | tool_roots], &overlaps?(path, &1)),
         false <- Enum.any?(system_mount_paths(), &overlaps_system_mount?(path, &1)) do
      {:ok, path}
    else
      _error -> {:error, :local_workspace_unavailable}
    end
  end

  defp overlaps_system_mount?(workspace, source) do
    overlaps?(workspace, source) or
      case Bubblewrap.realpath(source) do
        {:ok, resolved} -> overlaps?(workspace, resolved)
        {:error, _reason} -> false
      end
  end

  defp tool_roots(private_root) do
    :cympho
    |> Application.get_env(:local_sandbox_tool_roots, [])
    |> Enum.reduce_while({:ok, []}, fn root, {:ok, roots} ->
      with :absolute <- Path.type(root),
           {:ok, path} <- real_directory(root),
           false <- overlaps?(path, private_root) do
        {:cont, {:ok, [path | roots]}}
      else
        _error -> {:halt, @unavailable}
      end
    end)
    |> case do
      {:ok, roots} -> {:ok, Enum.reverse(roots)}
      error -> error
    end
  end

  defp real_directory(path) when is_binary(path) and path != "" do
    if Enum.any?(String.split(path, "/"), &(&1 in [".", ".."])) do
      :error
    else
      {:ok, Bubblewrap.direct_real_directory!(Path.absname(path), "Local sandbox path")}
    end
  rescue
    RuntimeError -> :error
  end

  defp real_directory(_path), do: :error

  defp tool_bin(root) do
    bin = Path.join(root, "bin")
    if File.dir?(bin), do: bin, else: root
  end

  defp command(%{command: original} = request, workspace, roots, path, private_root)
       when is_binary(original) do
    absolute? = Path.type(original) == :absolute
    has_slash? = String.contains?(original, "/")

    candidate =
      cond do
        original == "" or String.contains?(original, <<0>>) ->
          nil

        absolute? ->
          original

        has_slash? ->
          Path.join(workspace, original)

        true ->
          :os.find_executable(
            String.to_charlist(original),
            String.to_charlist(Enum.join(path, ":"))
          )
      end

    with path when is_binary(path) or is_list(path) <- candidate,
         {:ok, resolved} <- Bubblewrap.realpath(to_string(path)),
         true <- File.regular?(resolved) and not inside?(resolved, private_root) do
      cond do
        Enum.any?(["/usr", workspace | roots], &inside?(resolved, &1)) ->
          {:ok, resolved, []}

        request.operator_command? and (absolute? or not has_slash?) ->
          mounted? = Enum.any?(system_mount_paths(), &inside?(resolved, &1))
          {:ok, resolved, if(mounted?, do: [], else: ["--ro-bind", resolved, resolved])}

        true ->
          {:error, :local_command_unavailable}
      end
    else
      _error -> {:error, :local_command_unavailable}
    end
  end

  defp command(_request, _workspace, _roots, _path, _private_root),
    do: {:error, :local_command_unavailable}

  defp system_mount_paths do
    [
      "/usr"
      | Enum.map(Enum.chunk_every(system_mounts(), 3), fn ["--ro-bind", source, _target] ->
          source
        end)
    ]
  end

  defp overlaps?(path, root), do: inside?(path, root) or inside?(root, path)
  defp inside?(path, "/"), do: String.starts_with?(path, "/")
  defp inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp mount_args(home, roots, command_bind, workspace, read_only?) do
    ["--ro-bind", "/usr", "/usr"] ++
      Bubblewrap.usr_merged_symlink_args() ++
      [
        "--dev",
        "/dev",
        "--tmpfs",
        "/tmp",
        "--tmpfs",
        "/home",
        "--tmpfs",
        "/run",
        "--proc",
        "/proc",
        "--dir",
        "/etc",
        "--dir",
        "/etc/ssl"
      ] ++
      system_mounts() ++
      ["--bind", home, "/home/cympho"] ++
      Enum.flat_map(roots, &["--ro-bind", &1, &1]) ++
      command_bind ++ [if(read_only?, do: "--ro-bind", else: "--bind"), workspace, workspace]
  end

  defp system_mounts do
    path = "/etc/alternatives"
    alternatives = if File.exists?(path), do: ["--ro-bind", path, path], else: []
    Bubblewrap.system_ro_bind_args() ++ alternatives
  end

  defp check_launch(launch, deadline) do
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
      await_check(port, deadline)
    after
      PortKiller.close_and_await(port, [])
      drain_check_messages(port)
    end
  rescue
    ArgumentError -> @unavailable
    ErlangError -> @unavailable
  end

  defp drain_check_messages(port) do
    receive do
      {^port, _message} -> drain_check_messages(port)
    after
      0 -> :ok
    end
  end

  defp await_check(port, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      receive do
        {^port, {:exit_status, 0}} -> :ok
        {^port, {:exit_status, _status}} -> @unavailable
        {^port, {:data, _data}} -> await_check(port, deadline)
      after
        remaining -> @unavailable
      end
    else
      @unavailable
    end
  end
end
