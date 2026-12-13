defmodule Cympho.Monitor.Size do
  @moduledoc """
  Bounded byte counts of the installed application and of issue checkouts.

  `priv/monitor_home.py` walks them, as it walks Claude Code homes: the root is
  opened from `/` one real directory at a time, and every directory below it
  relative to its verified parent, never following a link. So a root with a
  link anywhere in its path is unknown, and a directory swapped for a link
  mid-walk is never entered. The one alias taken is macOS's fixed `/tmp` →
  `/private/tmp`; no other part of a path is resolved.

  Symlinks are never counted and a file with several hard links counts once
  per call. A call that runs out of its 200,000 entries, 64 levels or 20
  seconds, or meets an entry it cannot read, is unknown (`nil`) rather than
  partial, and once out of entries or time it stays out. Read-only: no file's
  contents are read and nothing is changed.
  """

  alias Cympho.Monitor.Home

  @max_entries 200_000

  @doc "Bytes under `root`, leaving out the `skip` directories; nil if unknown."
  @spec app(String.t(), [String.t()]) :: non_neg_integer() | nil
  def app(root, skip \\ []) do
    case Home.measure(["app", physical(root) | skip]) do
      {:ok, %{"sizes" => [bytes]}} when is_integer(bytes) and bytes >= 0 -> bytes
      _unknown -> nil
    end
  end

  @doc """
  Bytes of each `issue-<id>` checkout under `root`, in the order given, all in
  one walk: 0 if missing or not a real directory, nil if unknown. `:error` if
  the root itself cannot be read. Option `:max_entries` lowers the budget.
  """
  @spec checkouts(String.t(), [String.t()], keyword()) ::
          {:ok, [non_neg_integer() | nil]} | :error
  def checkouts(root, issue_ids, opts \\ []) do
    limit = min(Keyword.get(opts, :max_entries, @max_entries), @max_entries)
    input = Jason.encode!(%{issues: issue_ids, max_entries: limit})

    with {:ok, %{"sizes" => sizes}} when is_list(sizes) and length(sizes) == length(issue_ids) <-
           Home.measure(["workspaces", physical(root)], input),
         true <- Enum.all?(sizes, &(is_nil(&1) or (is_integer(&1) and &1 >= 0))) do
      {:ok, sizes}
    else
      _unknown -> :error
    end
  end

  defp physical("/tmp/" <> rest) do
    if :os.type() == {:unix, :darwin}, do: "/private/tmp/" <> rest, else: "/tmp/" <> rest
  end

  defp physical(path), do: path
end
