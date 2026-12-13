defmodule Cympho.Monitor.Home do
  @moduledoc """
  Saved Claude Code files in scoped local sandbox homes.

  Only `LocalSandbox.remembered_root()/homes/<company>/<agent>/<issue>` is read;
  no other home on the host is listed. An entry's `bytes` covers every regular
  file in the home, each inode once. The only removable files are
  `.claude/cache/changelog.md` (`:cache`) and, for `:sessions`, each
  `.claude/projects/<project>/<uuid>.jsonl` with its
  `<uuid>/subagents/agent-*.jsonl` files. Links, files with another hard link,
  settings, history, memory and every other file are kept.

  `priv/monitor_home.py` does the walking and unlinking under `python3 -I`,
  without following links. `delete/4` runs detached from its caller, one cleanup
  at a time on this node, under the lock a scoped `LocalSandbox` launch takes to
  select the home, and only while the issue has no orchestrator and no
  registered adapter worker. Callers decide eligibility and permission and pass
  only entries from `scan/1`.

  Options: `:guard`, a function given the removal step as a 0-arity function,
  run under the scope lock so the caller can recheck permission and lock its
  own records just before any file goes; it returns that step's result or an
  error instead. `:deadline_ms` (10 s): a cleanup that has not reached the
  files by then removes nothing and returns `{:error, :expired}`. The worker
  logs the final outcome itself, so a caller that gave up or died loses nothing.

  Every error but `:unknown` is a refusal before any file went. `{:error,
  :unknown}` means the removal started and stopped without a result (the
  helper failed, timed out or the worker died), so some files may be gone.
  A removal that returned a result is the outcome even if the guard fails after it.

  `measure/2` runs the same helper's read-only size walk for `Cympho.Monitor.Size`.
  """

  require Logger

  alias Cympho.AdapterSessions
  alias Cympho.Adapters.LocalSandbox
  alias Cympho.{Orchestrator, PortKiller}

  @pythons ["/usr/bin/python3", "/bin/python3"]
  @helper_ms 25_000
  @wait_ms 60_000
  @deadline_ms 10_000
  @max_output 8 * 1024 * 1024
  # Errors the helper reports before it unlinks anything.
  @errors %{
    "changed" => :changed,
    "not_found" => :not_found,
    "invalid" => :invalid,
    "unavailable" => :unavailable
  }
  @removal {__MODULE__, :removal}

  @doc false
  # One read-only helper command (`app` or `workspaces`) with an optional stdin line.
  def measure(args, input \\ nil), do: detached(fn -> helper(args, input) end, @wait_ms)

  def scan(company_id) do
    with true <- uuid?(company_id),
         root when is_binary(root) <- LocalSandbox.remembered_root(),
         {:ok, %{"homes" => homes}} when is_list(homes) <-
           measure(["scan", root, company_id]),
         entries = Enum.map(homes, &entry/1),
         false <- nil in entries do
      {:ok, entries}
    else
      nil -> {:ok, []}
      _error -> {:error, :unavailable}
    end
  end

  def delete(company_id, entry, kind, opts \\ [])

  def delete(
        company_id,
        %{agent_id: agent, issue_id: issue, fingerprint: fingerprint},
        kind,
        opts
      )
      when kind in [:cache, :sessions] do
    root = LocalSandbox.remembered_root()

    cond do
      not (Enum.all?([company_id, agent, issue], &uuid?/1) and fingerprint?(fingerprint)) ->
        {:error, :invalid}

      is_nil(root) ->
        {:error, :not_found}

      true ->
        args = ["delete", root, company_id, agent, issue, Atom.to_string(kind), fingerprint]
        metadata = [company_id: company_id, agent_id: agent, issue_id: issue, kind: kind]
        guard = Keyword.get(opts, :guard, fn delete -> delete.() end)
        within = Keyword.get(opts, :deadline_ms, @deadline_ms)
        deadline = System.monotonic_time(:millisecond) + within
        work = fn -> locked_delete(args, guard, deadline, metadata) end

        # Waits past the worker's deadline and helper limit: no reply by then
        # means the worker is still finishing or died while removing.
        case detached(work, within + @helper_ms + 5_000) do
          :lost ->
            log({:error, :unknown}, metadata)
            {:error, :unknown}

          result ->
            result
        end
    end
  end

  def delete(_company_id, _entry, _kind, _opts), do: {:error, :invalid}

  # Holds the node-wide cleanup lock, then the home's scope lock, until the
  # helper has exited, even if the caller is gone, and logs the outcome before
  # letting go.
  defp locked_delete(
         [_delete, _root, company, agent, issue | _rest] = args,
         guard,
         deadline,
         meta
       ) do
    remove = fn ->
      with :ok <- idle(issue), :ok <- in_time(deadline) do
        result = removed(helper(args, nil))
        Process.put(@removal, result)
        result
      end
    end

    cleanup = fn ->
      guarded = LocalSandbox.with_scoped_lock(company, agent, issue, fn -> guard.(remove) end)
      # Files that went stay gone, whatever the guard made of it afterwards.
      result = Process.delete(@removal) || guarded
      log(result, meta)
      result
    end

    case :global.trans({{__MODULE__, :cleanup}, self()}, cleanup, [node()], 0) do
      :aborted ->
        log({:error, :busy}, meta)
        {:error, :busy}

      result ->
        result
    end
  end

  defp in_time(deadline) do
    if System.monotonic_time(:millisecond) < deadline, do: :ok, else: {:error, :expired}
  end

  defp idle(issue) do
    case {orchestrator(issue), AdapterSessions.owners_for_issue(issue)} do
      {:unavailable, _owners} -> {:error, :unavailable}
      {_orchestrator, {:error, _reason}} -> {:error, :unavailable}
      {nil, {:ok, []}} -> :ok
      _active -> {:error, :active}
    end
  end

  defp orchestrator(issue) do
    Orchestrator.whereis(issue)
  rescue
    ArgumentError -> :unavailable
  end

  defp removed({:ok, %{"bytes" => bytes, "count" => count, "skipped" => skipped}})
       when is_integer(bytes) and is_integer(count) and is_integer(skipped) and
              bytes >= 0 and count >= 0 and skipped >= 0,
       do: {:ok, %{bytes: bytes, count: count, skipped: skipped}}

  defp removed({:ok, %{"error" => error}}) when is_map_key(@errors, error),
    do: {:error, Map.fetch!(@errors, error)}

  # The helper never started, so nothing was touched.
  defp removed({:error, :unavailable}), do: {:error, :unavailable}

  # It started and gave no usable result: it may have removed files first.
  defp removed(_result), do: {:error, :unknown}

  defp entry(%{
         "agent_id" => agent,
         "issue_id" => issue,
         "bytes" => bytes,
         "cache_bytes" => cache_bytes,
         "session_bytes" => session_bytes,
         "session_count" => session_count,
         "fingerprint" => fingerprint,
         "last_modified" => modified
       }) do
    if uuid?(agent) and uuid?(issue) and fingerprint?(fingerprint) and
         Enum.all?([bytes, cache_bytes, session_bytes, session_count], &count?/1) do
      %{
        agent_id: agent,
        issue_id: issue,
        bytes: bytes,
        cache_bytes: cache_bytes,
        session_bytes: session_bytes,
        session_count: session_count,
        fingerprint: fingerprint,
        last_modified: modified_at(modified)
      }
    end
  end

  defp entry(_home), do: nil

  defp modified_at(seconds) when is_integer(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, at} -> at
      {:error, _reason} -> nil
    end
  end

  defp modified_at(_seconds), do: nil

  # `{:error, :unavailable}` if the helper never started, `{:error, :unknown}`
  # if it started and gave no result, else its decoded JSON.
  defp helper(args, input) do
    script = Application.app_dir(:cympho, "priv/monitor_home.py")

    with python when is_binary(python) <- Enum.find(@pythons, &File.regular?/1),
         true <- File.regular?(script),
         {:ok, port} <- open(python, script, args) do
      try do
        if input, do: Port.command(port, [input, "\n"])
        collect(port, System.monotonic_time(:millisecond) + @helper_ms, [], 0)
      rescue
        ArgumentError -> {:error, :unknown}
      after
        PortKiller.close_and_await(port, [])
      end
    else
      _missing -> {:error, :unavailable}
    end
  end

  defp open(python, script, args) do
    {:ok,
     Port.open({:spawn_executable, python}, [
       :binary,
       :exit_status,
       :use_stdio,
       args: ["-I", script | args],
       cd: "/"
     ])}
  rescue
    ErlangError -> {:error, :unavailable}
  end

  defp collect(port, deadline, acc, size) do
    receive do
      {^port, {:data, data}} when size + byte_size(data) <= @max_output ->
        collect(port, deadline, [acc, data], size + byte_size(data))

      {^port, {:data, _data}} ->
        {:error, :unknown}

      {^port, {:exit_status, 0}} ->
        case Jason.decode(IO.iodata_to_binary(acc)) do
          {:ok, decoded} -> {:ok, decoded}
          {:error, _invalid} -> {:error, :unknown}
        end

      {^port, {:exit_status, _status}} ->
        {:error, :unknown}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:error, :unknown}
    end
  end

  # Runs fun in an unlinked process, so a killed caller cannot cut a cleanup
  # short and release its locks while files are still being removed. `:lost`
  # when fun died or gave no reply in time.
  defp detached(fun, wait_ms) do
    reply = Process.alias([:reply])
    {pid, monitor} = spawn_monitor(fn -> send(reply, {reply, fun.()}) end)

    receive do
      {^reply, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        Process.unalias(reply)
        :lost
    after
      wait_ms ->
        Process.unalias(reply)
        Process.demonitor(monitor, [:flush])

        receive do
          {^reply, _late} -> :ok
        after
          0 -> :ok
        end

        :lost
    end
  end

  defp log({:ok, result}, metadata) do
    Logger.info(
      "monitor home cleanup",
      [component: "monitor_home"] ++ metadata ++ Map.to_list(result)
    )
  end

  defp log({:error, :unknown}, metadata) do
    Logger.warning(
      "monitor home cleanup outcome unknown",
      [component: "monitor_home"] ++ metadata
    )
  end

  defp log({:error, reason}, metadata) do
    Logger.warning(
      "monitor home cleanup refused",
      [component: "monitor_home", reason: reason] ++ metadata
    )
  end

  defp uuid?(id) when is_binary(id) and byte_size(id) == 36, do: Ecto.UUID.cast(id) == {:ok, id}
  defp uuid?(_id), do: false

  defp fingerprint?(value) when is_binary(value) and byte_size(value) == 64,
    do: String.match?(value, ~r/\A[0-9a-f]{64}\z/)

  defp fingerprint?(_value), do: false

  defp count?(value), do: is_integer(value) and value >= 0
end
