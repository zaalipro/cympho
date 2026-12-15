defmodule Cympho.Native.Paths do
  @moduledoc """
  The only place that turns a model-supplied path into a filesystem path.
  Enforces the workspace boundary, the no-links rule and the .git write rule.
  Callers hold `Cympho.Native.Run.with_lock/2`; this module takes no lock.
  """

  @outside "Path is outside the issue workspace."
  @link "Path contains a symbolic link; Native file tools do not follow links."
  @unchecked "Path could not be checked; nothing was read or changed."
  @git "Native file tools do not write inside .git."

  @spec resolve(String.t(), term(), :read | :write) :: {:ok, String.t()} | {:error, String.t()}
  def resolve(workspace, "./" <> path, mode), do: resolve(workspace, path, mode)

  def resolve(workspace, path, mode) do
    with :ok <- check_raw(path),
         root = Path.expand(workspace),
         full = Path.join(root, path),
         true <- String.starts_with?(full, root <> "/") || {:error, @outside},
         parts = String.split(path, "/"),
         :ok <- check_git(parts, mode),
         :ok <- check_links(root, parts) do
      {:ok, full}
    end
  end

  @spec root_path(String.t()) :: String.t()
  def root_path(workspace), do: Path.expand(workspace)

  defp check_raw(path) when is_binary(path) and path != "" do
    cond do
      String.contains?(path, <<0>>) -> {:error, @outside}
      Path.type(path) == :absolute -> {:error, @outside}
      Enum.any?(String.split(path, "/"), &(&1 in ["", ".", ".."])) -> {:error, @outside}
      true -> :ok
    end
  end

  defp check_raw(_path), do: {:error, @outside}

  defp check_git([".git" | _], :write), do: {:error, @git}
  defp check_git(_parts, _mode), do: :ok

  defp check_links(root, parts) do
    parts
    |> Enum.reduce_while(root, fn part, prefix ->
      next = Path.join(prefix, part)

      case File.lstat(next) do
        {:ok, %File.Stat{type: :symlink}} -> {:halt, {:error, @link}}
        {:error, :enoent} -> {:halt, :ok}
        {:error, _} -> {:halt, {:error, @unchecked}}
        {:ok, _} -> {:cont, next}
      end
    end)
    |> case do
      prefix when is_binary(prefix) -> :ok
      result -> result
    end
  end
end
