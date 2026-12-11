defmodule Cympho.Workspace do
  @moduledoc """
  The Workspace context manages per-issue working directories.

  Each issue gets its own git-cloned workspace under a configurable root,
  allowing isolated agent work without conflicts.
  """

  require Logger

  @workspace_root Application.compile_env(:cympho, :workspace_root, "/tmp/cympho/workspaces")
  @recoverable_scaffold_dirs [".agents", ".codex", ".git"]
  @git_executables ["/usr/bin/git", "/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"]
  @git_overrides ~w(-c core.hooksPath=/dev/null -c core.fsmonitor=false)
  @git_inspection_timeout_ms 2_000
  @git_inspection_output_limit 16 * 1024

  alias Cympho.Adapters.{CodexAdapter, LocalSandbox}
  alias Cympho.{PullRequestContract, RuntimeContext}

  @doc """
  Returns the workspace root directory.
  """
  def workspace_root, do: @workspace_root

  @unsafe_cwd_prefixes ~w(/etc /usr /bin /sbin /var /System /private/etc)

  @doc """
  Returns true when `cwd` is an expanded absolute host path that is safe
  to use as a project or execution workspace directory.
  """
  @spec safe_host_cwd?(term()) :: boolean()
  def safe_host_cwd?(cwd) when is_binary(cwd) do
    trimmed = String.trim(cwd)

    cond do
      trimmed == "" ->
        false

      not String.starts_with?(trimmed, "/") ->
        false

      Enum.any?(Path.split(trimmed), &(&1 == "..")) ->
        false

      true ->
        expanded = Path.expand(trimmed)
        expanded != "/" and not unsafe_cwd_prefix?(expanded)
    end
  end

  def safe_host_cwd?(_cwd), do: false

  defp unsafe_cwd_prefix?(path) do
    Enum.any?(@unsafe_cwd_prefixes, fn prefix ->
      path == prefix or String.starts_with?(path, prefix <> "/")
    end)
  end

  @doc """
  Returns the workspace path for a given issue.
  """
  def workspace_path(issue_id) when is_binary(issue_id) do
    Path.join([@workspace_root, "issue-#{issue_id}"])
  end

  def workspace_path(%{id: issue_id}) do
    workspace_path(to_string(issue_id))
  end

  @doc false
  def check_managed_checkout(issue_id, mode \\ :strict, root \\ workspace_root())

  def check_managed_checkout(issue_id, mode, root)
      when is_binary(issue_id) and issue_id not in ["", ".", ".."] do
    with false <- String.contains?(issue_id, "/"),
         path = Path.join(root, "issue-#{issue_id}"),
         true <- managed_directory?(Path.dirname(path), mode),
         true <- managed_directory?(path, mode) do
      {:ok, path}
    else
      _ -> {:error, :managed_checkout_unavailable}
    end
  end

  def check_managed_checkout(_issue_id, _mode, _root), do: {:error, :managed_checkout_unavailable}

  # On Linux, a launch with a runtime context may bind only its own issue's
  # managed checkout. Other launches are not checked here.
  @doc false
  def verify_launch_checkout(issue, context, selected_cwd) do
    if not is_nil(context) and LocalSandbox.required?() do
      verify_context_checkout(issue, context, selected_cwd)
    else
      :ok
    end
  end

  defp verify_context_checkout(issue, %RuntimeContext{issue_id: id, cwd: cwd}, selected_cwd)
       when is_map(issue) and is_binary(id) and is_binary(cwd) do
    with true <- id == (Map.get(issue, :id) || Map.get(issue, "id")),
         true <- cwd == workspace_path(id),
         true <- selected_cwd == cwd,
         {:ok, ^cwd} <- check_managed_checkout(id) do
      :ok
    else
      _ -> {:error, :local_workspace_unavailable}
    end
  end

  defp verify_context_checkout(_issue, _context, _selected_cwd),
    do: {:error, :local_workspace_unavailable}

  defp managed_directory?(path, mode) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> true
      {:error, :enoent} -> mode == :provision
      _ -> false
    end
  end

  @doc """
  Creates a workspace for an issue by cloning the project repo.

  Returns `{:ok, workspace_path}` or `{:error, reason}`.
  """
  def create_for_issue(%{id: issue_id, project_id: project_id} = issue) do
    path = workspace_path(issue_id)

    with :ok <- ensure_root_exists(),
         :ok <- validate_path_is_safe(path),
         staging = Path.join(@workspace_root, ".staging-issue-#{issue_id}-#{private_suffix()}"),
         :ok <- File.mkdir(staging) do
      result =
        try do
          stage_and_publish(staging, path, project_id, issue)
        after
          _ = File.rm_rf(staging)
        end

      case result do
        :ok -> {:ok, path}
        failure -> create_failure(failure, path)
      end
    end
  end

  defp stage_and_publish(staging, path, project_id, issue) do
    with {:ok, _} <- clone_repo(project_id, staging),
         {:ok, _branch} <- checkout_issue_branch(staging, issue) do
      case File.rename(staging, path) do
        :ok -> :ok
        {:error, reason} -> {:rename_failed, reason}
      end
    end
  end

  defp create_failure({:rename_failed, reason}, path) when reason in [:eexist, :enotempty] do
    case git_workspace?(path) do
      true -> {:ok, path}
      false -> {:error, {:workspace_not_git_repo, path}}
      {:error, _reason} = error -> error
    end
  end

  defp create_failure({:rename_failed, _reason}, path),
    do: {:error, {:workspace_not_git_repo, path}}

  defp create_failure({:error, _reason} = error, _path), do: error

  @doc false
  def local_repo_source_not_allowed_message do
    "this project's repository setting names a folder on this server; set the project's repository URL to an http(s) address, or clear the project's repository settings to use the server's default repository"
  end

  @doc """
  Ensures an issue has a usable runtime workspace.

  Repo-configured issues are cloned on first use. An absent or empty path is
  safe to provision, as is the known empty control-directory scaffold left by
  local agent CLIs. Existing Git checkouts are reused. Any other non-empty,
  non-Git path is preserved and rejected rather than overwritten.

  Issues without a configured repository retain the plain-directory fallback.
  """
  def ensure_for_issue(%{id: issue_id} = issue) do
    path = workspace_path(issue_id)

    with :ok <- ensure_root_exists(),
         :ok <- validate_path_is_safe(path) do
      case repo_url_for_issue(issue) do
        {:ok, _repo_url} -> ensure_repo_workspace(issue, path)
        {:error, :no_repo_configured} -> ensure_plain_workspace(path)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Writes the issue prompt to a markdown file in the workspace.

  Returns `:ok` or `{:error, reason}`.
  """
  def write_prompt_file(%{id: issue_id}, prompt) do
    with {:ok, leaf} <- prompt_checkout(issue_id) do
      temp = Path.join(leaf, ".PROMPT.md.#{private_suffix()}.tmp")
      final = Path.join(leaf, "PROMPT.md")

      case File.write(temp, prompt, [:exclusive]) do
        {:error, :eexist} = error ->
          error

        written ->
          result = with :ok <- written, do: File.rename(temp, final)
          if result != :ok, do: File.rm(temp)
          result
      end
    end
  end

  defp prompt_checkout(issue_id) do
    if LocalSandbox.required?() do
      check_managed_checkout(issue_id)
    else
      path = workspace_path(issue_id)
      with :ok <- validate_path_is_safe(path), do: {:ok, path}
    end
  end

  @doc """
  Removes the workspace directory for a given issue only if no run may own it.

  This ownership check is exact on Linux, where a managed checkout belongs to
  one issue. Where runs can share a recorded directory, it reduces the risk
  but cannot guarantee that no other issue is using it. A tree left under a
  private name stays until the server's temporary directory is emptied.

  Returns `:ok` or `{:error, reason}`.
  """
  def remove_issue_workspaces(%{id: issue_id}) do
    path = workspace_path(issue_id)

    with :ok <- validate_path_is_safe(path),
         false <- workspace_in_use?(issue_id),
         removing = Path.join(@workspace_root, ".removing-issue-#{issue_id}-#{private_suffix()}"),
         :ok <- File.rename(path, removing),
         false <- workspace_in_use?(issue_id) do
      remove_workspace(removing)
    else
      true -> {:error, :workspace_in_use}
      {:error, :enoent} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp workspace_in_use?(issue_id) do
    pid = Cympho.Orchestrator.whereis(issue_id)

    (is_pid(pid) and Process.alive?(pid)) or
      Cympho.AdapterSessions.owners_for_issue(issue_id) != {:ok, []}
  rescue
    _ -> true
  catch
    :exit, _ -> true
  end

  defp private_suffix, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  @doc """
  Removes a workspace directory.

  Returns `:ok` or `{:error, reason}`.
  """
  def remove_workspace(path) when is_binary(path) do
    with :ok <- validate_path_is_safe(path) do
      case File.rm_rf(path) do
        {:ok, _} -> :ok
        {:error, reason, _} -> {:error, reason}
      end
    end
  end

  defp ensure_root_exists do
    case File.mkdir_p(@workspace_root) do
      :ok -> :ok
      {:error, reason} -> {:error, {:cannot_create_root, reason}}
    end
  end

  defp validate_path_is_safe(path) do
    root = Path.expand(@workspace_root)
    expanded = Path.expand(path)

    if expanded == root or String.starts_with?(expanded, root <> "/") do
      :ok
    else
      {:error, :path_outside_workspace}
    end
  end

  defp git_executable do
    Enum.find(@git_executables, &File.regular?/1)
  end

  @doc false
  def git_inspect(dir, args, opts \\ []) do
    deadline =
      System.monotonic_time(:millisecond) +
        Keyword.get(opts, :timeout_ms, @git_inspection_timeout_ms)

    with executable when is_binary(executable) <- git_executable(),
         {:ok, _output, _status} = result <- run_git_inspection(executable, dir, args, deadline) do
      result
    else
      _incomplete ->
        Logger.warning("host Git inspection did not finish", component: "workspace")
        {:error, :git_inspection_incomplete}
    end
  end

  defp run_git_inspection(executable, dir, args, deadline) do
    CodexAdapter.with_port_worker(deadline, fn deadline, owner ->
      env =
        Enum.map(git_env(), fn {key, value} ->
          {String.to_charlist(key), String.to_charlist(value)}
        end)

      launch = %{
        executable: executable,
        args: @git_overrides ++ ["-C", Path.absname(dir) | args],
        env: env,
        cd: "/"
      }

      CodexAdapter.probe_port(launch, deadline, owner, @git_inspection_output_limit)
    end)
  catch
    :exit, _reason -> :error
  end

  defp git_env do
    if LocalSandbox.required?() do
      [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    else
      []
    end
  end

  defp git_cmd(args, opts \\ []) do
    case git_executable() do
      nil -> {:error, :git_unavailable}
      executable -> System.cmd(executable, @git_overrides ++ args, [env: git_env()] ++ opts)
    end
  end

  defp clone_repo(project_id, path) do
    with {:ok, repo_url, source} <- repo_source(project_id),
         {:ok, config} <- clone_config(repo_url, source) do
      case git_cmd(config ++ ["clone", "--quiet", "--no-local", "--", repo_url, path]) do
        {:error, _reason} = error -> error
        {_output, 0} -> {:ok, path}
        {output, exit_code} -> {:error, {:git_clone_failed, exit_code, output}}
      end
    end
  end

  defp clone_config(repo_url, source) do
    if source == :project and LocalSandbox.required?() do
      case normalize_repository_identity(repo_url) do
        {:ok, "local://" <> _} -> {:error, :local_repo_source_not_allowed}
        _ -> {:ok, ["-c", "protocol.file.allow=never"]}
      end
    else
      {:ok, []}
    end
  end

  defp repo_url_for_issue(%{project_id: project_id}) when is_binary(project_id),
    do: get_repo_url(project_id)

  defp repo_url_for_issue(_issue), do: {:error, :no_repo_configured}

  defp ensure_repo_workspace(issue, path) do
    with false <- git_workspace?(path) do
      cond do
        not File.exists?(path) ->
          create_for_issue(issue)

        recoverable_scaffold?(path) ->
          with :ok <- remove_empty_scaffold(path) do
            create_for_issue(issue)
          end

        true ->
          {:error, {:workspace_not_git_repo, path}}
      end
    else
      true -> {:ok, path}
      {:error, _reason} = error -> error
    end
  end

  defp ensure_plain_workspace(path) do
    case File.mkdir_p(path) do
      :ok -> {:ok, path}
      {:error, reason} -> {:error, {:cannot_create_workspace, reason}}
    end
  end

  defp git_workspace?(path) do
    if direct_directory?(path) do
      case git_inspect(path, ["rev-parse", "--show-prefix"]) do
        {:ok, prefix, 0} -> String.trim(prefix) == ""
        {:ok, _output, _exit_code} -> false
        {:error, _reason} = error -> error
      end
    else
      false
    end
  end

  defp recoverable_scaffold?(path) do
    if direct_directory?(path) do
      case File.ls(path) do
        {:ok, entries} -> Enum.all?(entries, &(&1 in @recoverable_scaffold_dirs))
        {:error, _reason} -> false
      end
    else
      false
    end
  end

  defp direct_directory?(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> true
      _ -> false
    end
  end

  # Only empty directories with the allowlisted control names are removed.
  # File.rmdir/1 refuses non-empty directories, so a concurrent writer turns
  # this into a safe failure instead of losing its files.
  defp remove_empty_scaffold(path) do
    with {:ok, entries} <- File.ls(path),
         true <- Enum.all?(entries, &(&1 in @recoverable_scaffold_dirs)),
         :ok <- remove_empty_scaffold_entries(path, entries),
         :ok <- File.rmdir(path) do
      :ok
    else
      _ -> {:error, {:workspace_not_git_repo, path}}
    end
  end

  defp remove_empty_scaffold_entries(path, entries) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case File.rmdir(Path.join(path, entry)) do
        :ok -> {:cont, :ok}
        {:error, _reason} -> {:halt, {:error, :not_empty}}
      end
    end)
  end

  defp checkout_issue_branch(path, issue) do
    branch_name = PullRequestContract.branch_name(issue)

    case git_cmd(["checkout", "-B", branch_name], cd: path) do
      {:error, _reason} = error -> error
      {_output, 0} -> {:ok, branch_name}
      {output, exit_code} -> {:error, {:git_checkout_failed, exit_code, output}}
    end
  end

  @doc """
  Returns a stable, credential-free fingerprint for a repository location.

  Equivalent HTTPS and SSH remote forms share an identity, while local paths
  are expanded before hashing. URLs containing query strings, fragments, or
  HTTP credentials are rejected so secret-bearing repository URLs cannot
  become runtime trust evidence.
  """
  @spec repository_fingerprint(String.t()) ::
          {:ok, String.t()} | {:error, :invalid_repo_url}
  def repository_fingerprint(repo_url) when is_binary(repo_url) do
    with {:ok, identity} <- normalize_repository_identity(repo_url) do
      fingerprint =
        :sha256
        |> :crypto.hash(identity)
        |> Base.encode16(case: :lower)

      {:ok, fingerprint}
    end
  end

  def repository_fingerprint(_repo_url), do: {:error, :invalid_repo_url}

  @doc """
  Resolves the repository URL for a project.

  Uses the project's canonical `repo_url` field, then the legacy `repo_url`
  setting, and finally the `:workspace_default_repo` application env. Returns
  `{:ok, url}` or `{:error, :no_repo_configured}`.
  """
  def get_repo_url(project_id) when is_binary(project_id) do
    with {:ok, url, _source} <- repo_source(project_id), do: {:ok, url}
  end

  defp repo_source(project_id) when is_binary(project_id) do
    case Cympho.Projects.get_project(project_id) do
      {:ok, %{repo_url: url}} when is_binary(url) and url != "" ->
        {:ok, url, :project}

      {:ok, project} ->
        legacy_or_fallback_repo_url(project.settings)

      {:error, :not_found} ->
        fallback_repo_url()
    end
  end

  defp legacy_or_fallback_repo_url(%{"repo_url" => url})
       when is_binary(url) and url != "" do
    # `<transport>::<address>` invokes a git remote helper (e.g. `ext::`),
    # which the scp-style matcher below would otherwise accept.
    with false <- String.match?(url, ~r/\A\s*[A-Za-z][A-Za-z0-9+.-]*::/),
         {:ok, _identity} <- normalize_repository_identity(url) do
      {:ok, url, :project}
    else
      _invalid -> fallback_repo_url()
    end
  end

  defp legacy_or_fallback_repo_url(_settings), do: fallback_repo_url()

  defp fallback_repo_url do
    case Application.get_env(:cympho, :workspace_default_repo) do
      nil -> {:error, :no_repo_configured}
      "" -> {:error, :no_repo_configured}
      url -> {:ok, url, :operator}
    end
  end

  defp normalize_repository_identity(repo_url) do
    repo_url = String.trim(repo_url)

    cond do
      repo_url == "" ->
        {:error, :invalid_repo_url}

      scp_repository_url?(repo_url) ->
        normalize_scp_repository_identity(repo_url)

      true ->
        normalize_uri_repository_identity(URI.parse(repo_url), repo_url)
    end
  end

  defp scp_repository_url?(repo_url) do
    not String.contains?(repo_url, "://") and
      String.match?(repo_url, ~r/\A(?:[^@\/:\s]+@)?[^\/:\s]+:[^?#\s]+\z/)
  end

  defp normalize_scp_repository_identity(repo_url) do
    case Regex.named_captures(
           ~r/\A(?:(?<user>[^@\/:\s]+)@)?(?<host>[^\/:\s]+):(?<path>[^?#\s]+)\z/,
           repo_url
         ) do
      %{"host" => host, "path" => path, "user" => user} ->
        normalize_remote_identity(host, nil, path, optional_capture(user))

      _captures ->
        {:error, :invalid_repo_url}
    end
  end

  defp normalize_uri_repository_identity(
         %URI{scheme: scheme, host: host, path: path, query: nil, fragment: nil} = uri,
         _repo_url
       )
       when scheme in ["git", "ssh"] and is_binary(host) and is_binary(path) do
    if valid_ssh_userinfo?(uri.userinfo) do
      normalize_remote_identity(host, non_default_port(uri), path, uri.userinfo)
    else
      {:error, :invalid_repo_url}
    end
  end

  defp normalize_uri_repository_identity(
         %URI{
           scheme: scheme,
           host: host,
           path: path,
           query: nil,
           fragment: nil,
           userinfo: nil
         } = uri,
         _repo_url
       )
       when scheme in ["http", "https"] and is_binary(host) and is_binary(path) do
    normalize_remote_identity(host, non_default_port(uri), path, nil)
  end

  defp normalize_uri_repository_identity(
         %URI{
           scheme: "file",
           host: host,
           path: path,
           query: nil,
           fragment: nil,
           userinfo: nil
         },
         _repo_url
       )
       when host in [nil, "", "localhost"] and is_binary(path) do
    normalize_local_identity(path)
  end

  defp normalize_uri_repository_identity(%URI{scheme: nil}, repo_url) do
    normalize_local_identity(repo_url)
  end

  defp normalize_uri_repository_identity(_uri, _repo_url), do: {:error, :invalid_repo_url}

  defp normalize_remote_identity(host, port, path, ssh_username) do
    path =
      path
      |> String.trim("/")
      |> String.replace(~r/\.git\z/i, "")

    cond do
      path == "" ->
        {:error, :invalid_repo_url}

      Enum.any?(String.split(path, "/"), &(&1 in ["", ".", ".."])) ->
        {:error, :invalid_repo_url}

      true ->
        authority =
          ssh_identity_prefix(ssh_username) <>
            String.downcase(host) <>
            if(port, do: ":#{port}", else: "")

        {:ok, "remote://#{authority}/#{path}"}
    end
  end

  defp normalize_local_identity(path) do
    path = String.trim(path)

    if path == "" do
      {:error, :invalid_repo_url}
    else
      {:ok, "local://#{Path.expand(path)}"}
    end
  end

  defp valid_ssh_userinfo?(nil), do: true

  defp valid_ssh_userinfo?(userinfo) do
    userinfo != "" and
      not String.contains?(userinfo, ":") and
      String.match?(userinfo, ~r/\A[^@\/:\s]+\z/)
  end

  defp optional_capture(""), do: nil
  defp optional_capture(value), do: value

  defp ssh_identity_prefix(username) when username in [nil, "git"], do: ""
  defp ssh_identity_prefix(username), do: "#{username}@"

  defp non_default_port(%URI{scheme: scheme, port: port}) do
    if port in [nil, URI.default_port(scheme)], do: nil, else: port
  end
end
