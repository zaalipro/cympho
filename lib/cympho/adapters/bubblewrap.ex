defmodule Cympho.Adapters.Bubblewrap do
  @moduledoc false

  @realpath_executables ["/usr/bin/realpath", "/bin/realpath"]
  @bwrap_executables ["/usr/bin/bwrap", "/bin/bwrap"]

  # A web-only release has no local agents: no launcher, so every local CLI
  # launch and probe is refused.
  def binary do
    if Application.get_env(:cympho, :web_only?) == true, do: nil, else: find_binary()
  end

  defp find_binary do
    configured = Application.get_env(:cympho, :codex_bwrap_path)

    ([configured] ++ @bwrap_executables ++ [System.find_executable("bwrap")])
    |> Enum.find(fn
      path when is_binary(path) and path != "" -> File.regular?(path)
      _path -> false
    end)
  end

  def namespace_args do
    [
      "--die-with-parent",
      "--new-session",
      "--unshare-user",
      "--unshare-ipc",
      "--unshare-pid",
      "--unshare-uts",
      "--unshare-cgroup-try",
      "--share-net",
      "--cap-drop",
      "ALL"
    ]
  end

  def usr_merged_symlink_args do
    [
      {"usr/bin", "/bin"},
      {"usr/sbin", "/sbin"},
      {"usr/lib", "/lib"},
      {"usr/lib64", "/lib64"}
    ]
    |> Enum.flat_map(fn {source, destination} ->
      if File.dir?(Path.join("/", source)) do
        ["--symlink", source, destination]
      else
        []
      end
    end)
  end

  def system_ro_bind_args do
    [
      "/etc/resolv.conf",
      "/etc/hosts",
      "/etc/nsswitch.conf",
      "/etc/passwd",
      "/etc/group",
      "/etc/ssl/certs",
      "/etc/ssl/openssl.cnf",
      "/etc/ld.so.cache",
      "/etc/localtime"
    ]
    |> Enum.flat_map(fn path ->
      if File.exists?(path), do: ["--ro-bind", path, path], else: []
    end)
  end

  def direct_real_directory!(path, label) when is_binary(path) do
    with {:ok, %File.Stat{type: :directory}} <- File.lstat(path),
         {:ok, real_path} <- realpath(path) do
      real_path
    else
      _reason -> raise "#{label} must be a direct, existing directory"
    end
  end

  def direct_real_directory!(_path, label),
    do: raise("#{label} must be a direct, existing directory")

  def direct_real_file(path) when is_binary(path) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, real_path} <- realpath(path) do
      {:ok, real_path}
    else
      _reason -> :error
    end
  end

  def direct_real_file(_path), do: :error

  def direct_real_socket(path) when is_binary(path) do
    with {:ok, %File.Stat{type: :other}} <- File.lstat(path),
         {:ok, real_path} <- realpath(path) do
      {:ok, real_path}
    else
      _reason -> :error
    end
  end

  def direct_real_socket(_path), do: :error

  def realpath(path) do
    case Enum.find(@realpath_executables, &File.regular?/1) do
      nil ->
        {:error, :realpath_unavailable}

      executable ->
        case System.cmd(executable, [path], stderr_to_stdout: true) do
          {resolved, 0} ->
            {:ok, resolved |> String.trim_trailing("\n") |> String.trim_trailing("\r")}

          {_output, _status} ->
            {:error, :realpath_failed}
        end
    end
  end
end
