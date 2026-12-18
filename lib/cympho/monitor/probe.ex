defmodule Cympho.Monitor.Probe do
  @moduledoc """
  Passive, read-only host and agent memory readings for the operator monitor.

  One sample reads host RAM, host load, the application volume (`df -P -k`),
  BEAM allocated bytes, and the resident memory of launched local agent CLIs.
  On Linux an agent's bytes are the VmRSS of the single OS process its
  registered adapter worker opened as a Port, plus everything under it,
  found by walking `/proc/<pid>/task/*/children` down from that launch
  root and stopping at any other agent's root. Off Linux the same tree is
  summed from one `ps` snapshot instead. `sample/0` also reports the
  one-minute load (first field of `/proc/loadavg`, with the logical core
  count; `nil` off Linux) and, per agent, how many workers are still
  starting.

  Each local worker is sorted into exactly one state. A worker whose
  launch the adapter has not confirmed yet (`start_pending?`) counts
  toward its agent's `starting` total and never blanks it. A worker whose
  Port is gone — before the snapshot or by the re-check after it — is
  ended and skipped. An ambiguous Port (none or several connected to the
  worker, or a root that changed under the snapshot), or a tree that
  cannot be read, makes that agent's reading `nil`. Only measured workers
  are summed. `agents_sample/0` returns just the agent readings, with no
  host reads, for the fast live tick.

  Anything ambiguous or not yet launched is `nil`, never zero. When the
  worker ledger itself is unavailable (`{:error, :not_started}`), the
  sample carries `ledger?: false` so an empty agent map is unknown, not
  evidence that nothing runs.
  `runtimes` names the local harness each such agent's worker runs, which a
  runtime-profile fallback can make differ from the agent's configuration.
  Nothing is signalled, and no PID, token, path or command leaves this module.
  """

  alias Cympho.AdapterSessions
  alias Cympho.Adapters.Adapter
  alias Cympho.RuntimeAdmission.MemoryProbe

  @command_timeout_ms 2_000
  @max_tree_processes 4_096

  @spec sample() :: map()
  def sample do
    {agents, active, runtimes, starting, ledger?} = measure(AdapterSessions.active_sessions())

    %{
      at: DateTime.utc_now() |> DateTime.truncate(:second),
      ram: ram(),
      disk: disk(),
      load: load(),
      app_ram: :erlang.memory(:total),
      agents: agents,
      active: active,
      runtimes: runtimes,
      starting: starting,
      ledger?: ledger?
    }
  end

  @doc """
  Agents-only sample: `%{at, agents, active, runtimes, starting, ledger?}`
  with no host readings (no RAM, disk, load or BEAM bytes), for the fast
  live tick. `ledger?: false` when the worker ledger was unavailable.
  """
  @spec agents_sample() :: map()
  def agents_sample do
    {agents, active, runtimes, starting, ledger?} = measure(AdapterSessions.active_sessions())

    %{
      at: DateTime.utc_now() |> DateTime.truncate(:second),
      agents: agents,
      active: active,
      runtimes: runtimes,
      starting: starting,
      ledger?: ledger?
    }
  end

  @doc false
  def measure({:ok, sessions}) do
    measure_sessions(sessions)
  end

  def measure(_unavailable), do: {%{}, nil, %{}, %{}, false}

  defp measure_sessions(sessions) do
    workers =
      for %{pid: pid} = session <- sessions,
          {company_id, agent_id, adapter} <- [AdapterSessions.monitor_tag(pid)],
          do: {pid, session, {company_id, agent_id}, {company_id, adapter}}

    active = Enum.frequencies_by(workers, &elem(&1, 3))

    local =
      for {pid, session, agent_key, {_company_id, adapter}} <- workers,
          local?(session, adapter),
          do: {pid, session, agent_key, adapter}

    classified =
      Enum.map(local, fn {pid, session, agent_key, adapter} ->
        {pid, agent_key, adapter, classify(pid, session)}
      end)

    candidates =
      for {pid, agent_key, _adapter, {:candidate, root}} <- classified,
          do: {pid, agent_key, root}

    values = tree_values(candidates)

    outcomes =
      Enum.map(classified, fn {pid, agent_key, adapter, state} ->
        outcome(pid, agent_key, adapter, state, values)
      end)

    summarize(outcomes, active)
  end

  # Per-worker state: :starting (launch not yet confirmed), :ended (no Port
  # connected to this worker), :ambiguous, or {:candidate, {port, os_pid}}.
  defp classify(pid, session) do
    if start_pending?(session) do
      :starting
    else
      case port_root(pid) do
        {:ok, root} -> {:candidate, root}
        :none -> :ended
        :ambiguous -> :ambiguous
      end
    end
  end

  defp start_pending?(%{recovery_claim: %{start_pending?: true}}), do: true
  defp start_pending?(_session), do: false

  # Exactly one Port connected to this worker names the launch root. No
  # such Port means it already ended; anything else cannot be attributed.
  defp port_root(pid) do
    case Process.info(pid, :links) do
      {:links, links} ->
        ports =
          for p <- links, is_port(p), Port.info(p, :connected) == {:connected, pid}, do: p

        case ports do
          [port] ->
            case Port.info(port, :os_pid) do
              {:os_pid, os_pid} when is_integer(os_pid) -> {:ok, {port, os_pid}}
              _ -> :ambiguous
            end

          [] ->
            :none

          _ ->
            :ambiguous
        end

      nil ->
        :none

      _ ->
        :ambiguous
    end
  end

  # Bytes per candidate worker pid: integer when measured, nil when the
  # tree could not be read (which poisons that agent, never zeroes it).
  defp tree_values([]), do: %{}

  defp tree_values(candidates) do
    if linux?() do
      counts =
        candidates
        |> Enum.map(fn {_pid, _agent_key, {_port, os_pid}} -> os_pid end)
        |> Enum.frequencies()

      root_set = MapSet.new(Map.keys(counts))

      Map.new(candidates, fn {pid, _agent_key, {_port, os_pid}} ->
        # A root shared by two workers owns nothing, as in `attribute/2`.
        value =
          if counts[os_pid] == 1,
            do: tree_rss(os_pid, MapSet.delete(root_set, os_pid))

        {pid, value}
      end)
    else
      roots = for {pid, _agent_key, {_port, os_pid}} <- candidates, do: {pid, os_pid}
      attribute(roots, ps_snapshot())
    end
  end

  # The Port must still be the same open process after the tree was read.
  defp outcome(_pid, agent_key, adapter, :starting, _values),
    do: {:starting, agent_key, adapter}

  defp outcome(_pid, _agent_key, _adapter, :ended, _values), do: :ended

  defp outcome(_pid, agent_key, adapter, :ambiguous, _values),
    do: {:unknown, agent_key, adapter}

  defp outcome(pid, agent_key, adapter, {:candidate, root}, values) do
    case port_root(pid) do
      {:ok, ^root} -> {:measured, agent_key, adapter, values[pid]}
      :none -> :ended
      _ -> {:unknown, agent_key, adapter}
    end
  end

  # Ended workers contribute nothing. Every other local worker keeps its
  # agent present: measured bytes summed, `nil` when any worker is unknown
  # or unreadable or none measured yet, plus the count of starting ones.
  defp summarize(outcomes, active) do
    grouped =
      outcomes
      |> Enum.reject(&(&1 == :ended))
      |> Enum.group_by(&elem(&1, 1))

    agents =
      Map.new(grouped, fn {agent_key, rows} ->
        measured = for {:measured, _, _, bytes} <- rows, is_integer(bytes), do: bytes

        value =
          cond do
            Enum.any?(rows, &unknown?/1) -> nil
            measured != [] -> Enum.sum(measured)
            true -> nil
          end

        {agent_key, value}
      end)

    starting =
      grouped
      |> Enum.map(fn {agent_key, rows} ->
        {agent_key, Enum.count(rows, &match?({:starting, _, _}, &1))}
      end)
      |> Enum.reject(fn {_agent_key, count} -> count == 0 end)
      |> Map.new()

    # One harness per agent; two different local ones keep the lower atom, so it is stable.
    runtimes =
      Map.new(grouped, fn {agent_key, rows} ->
        {agent_key, rows |> Enum.map(&elem(&1, 2)) |> Enum.min()}
      end)

    {agents, active, runtimes, starting, true}
  end

  defp unknown?({:unknown, _, _}), do: true
  defp unknown?({:measured, _, _, nil}), do: true
  defp unknown?(_row), do: false

  @doc false
  def tree_rss(os_pid) when is_integer(os_pid) and os_pid > 0,
    do: tree_rss(os_pid, MapSet.new())

  def tree_rss(_os_pid), do: nil

  defp tree_rss(os_pid, stop_pids) do
    if linux?(), do: walk_tree(os_pid, stop_pids)
  end

  # Depth-first over /proc children; the nearest other agent's root is a
  # boundary: neither counted nor descended into.
  defp walk_tree(root, stop_pids) do
    case walk_stack([root], root, stop_pids, MapSet.new(), 0) do
      {:ok, total_kib} -> total_kib * 1024
      :error -> nil
    end
  end

  defp walk_stack([], _root, _stop_pids, _seen, total_kib), do: {:ok, total_kib}

  defp walk_stack([pid | rest], root, stop_pids, seen, total_kib) do
    cond do
      MapSet.member?(seen, pid) ->
        walk_stack(rest, root, stop_pids, seen, total_kib)

      pid != root and MapSet.member?(stop_pids, pid) ->
        walk_stack(rest, root, stop_pids, seen, total_kib)

      MapSet.size(seen) >= @max_tree_processes ->
        :error

      true ->
        seen = MapSet.put(seen, pid)

        case proc_rss_kib(pid) do
          {:ok, kib} ->
            case proc_children(pid) do
              {:ok, children} ->
                walk_stack(children ++ rest, root, stop_pids, seen, total_kib + kib)

              :gone when pid != root ->
                walk_stack(rest, root, stop_pids, seen, total_kib + kib)

              _ ->
                :error
            end

          # A child that exits mid-walk, or has no VmRSS (a zombie), adds
          # nothing; the root vanishing or unreadable poisons the reading.
          :gone when pid != root ->
            walk_stack(rest, root, stop_pids, seen, total_kib)

          :missing when pid != root ->
            walk_stack(rest, root, stop_pids, seen, total_kib)

          _ ->
            :error
        end
    end
  end

  defp proc_rss_kib(pid) do
    case File.read("/proc/#{pid}/status") do
      {:ok, content} ->
        case parse_vm_rss(content) do
          {:ok, kib} -> {:ok, kib}
          :error -> :missing
        end

      # :enoent and :esrch both mean the task was reaped mid-read: vanished.
      {:error, reason} when reason in [:enoent, :esrch] ->
        :gone

      {:error, _reason} ->
        :unreadable
    end
  end

  defp proc_children(pid) do
    case File.ls("/proc/#{pid}/task") do
      {:ok, thread_ids} -> read_thread_children(pid, thread_ids)
      {:error, reason} when reason in [:enoent, :esrch] -> :gone
      {:error, _reason} -> :error
    end
  end

  defp read_thread_children(pid, thread_ids) do
    Enum.reduce_while(thread_ids, {:ok, []}, fn thread_id, {:ok, children} ->
      case File.read("/proc/#{pid}/task/#{thread_id}/children") do
        {:ok, output} ->
          {:cont, {:ok, parse_pids(output) ++ children}}

        {:error, reason} when reason in [:enoent, :esrch] ->
          {:cont, {:ok, children}}

        {:error, _reason} ->
          {:halt, :error}
      end
    end)
  end

  defp parse_pids(output) do
    output
    |> String.split()
    |> Enum.flat_map(fn field ->
      case Integer.parse(field) do
        {pid, ""} when pid > 0 -> [pid]
        _ -> []
      end
    end)
  end

  @doc false
  def attribute(roots, {:ok, rows}) do
    parents = Map.new(rows, fn {pid, ppid, _rss} -> {pid, ppid} end)
    counts = roots |> Enum.map(&elem(&1, 1)) |> Enum.reject(&is_nil/1) |> Enum.frequencies()
    owned = for {pid, 1} <- counts, Map.has_key?(parents, pid), into: %{}, do: {pid, 0}

    totals =
      Enum.reduce(rows, owned, fn {pid, _ppid, rss}, acc ->
        root = owner(pid, parents, counts, map_size(parents))
        if Map.has_key?(acc, root), do: Map.update!(acc, root, &(&1 + rss)), else: acc
      end)

    Map.new(roots, fn {id, root} ->
      {id, if(kib = Map.get(totals, root), do: kib * 1024)}
    end)
  end

  def attribute(roots, _missing), do: Map.new(roots, fn {id, _root} -> {id, nil} end)

  @doc false
  def parse_ps(output) do
    rows = output |> String.split("\n", trim: true) |> Enum.map(&ps_row/1)

    if rows != [] and Enum.all?(rows) and
         length(Enum.uniq_by(rows, &elem(&1, 0))) == length(rows),
       do: {:ok, rows},
       else: :error
  end

  @doc false
  def parse_vm_rss(content) when is_binary(content) do
    case Regex.run(~r/^VmRSS:\s+(\d+)\s+kB/m, content) do
      [_line, kib] -> {:ok, String.to_integer(kib)}
      _ -> :error
    end
  end

  def parse_vm_rss(_content), do: :error

  @doc false
  def parse_loadavg(output, cores) when is_binary(output) and is_integer(cores) and cores > 0 do
    case String.split(output) do
      [first | _rest] ->
        case Float.parse(first) do
          {one, _remainder} when one >= 0 -> %{one: one, cores: cores}
          _ -> nil
        end

      [] ->
        nil
    end
  end

  def parse_loadavg(_output, _cores), do: nil

  @doc false
  def parse_df(output) do
    with [_header, line] <- String.split(output, "\n", trim: true),
         [_, total, used, available] <- Regex.run(~r/\s(\d+)\s+(\d+)\s+(\d+)\s+\d+%\s/, line),
         {total, used, available} when total > 0 <-
           {kib(total), kib(used), kib(available)} do
      %{total: total, used: used, available: available}
    else
      _ -> nil
    end
  end

  # The nearest registered root above a process owns it; duplicated roots own nothing.
  defp owner(pid, parents, counts, steps) do
    cond do
      Map.has_key?(counts, pid) -> pid
      steps == 0 -> nil
      true -> owner_of_parent(Map.get(parents, pid), parents, counts, steps)
    end
  end

  defp owner_of_parent(nil, _parents, _counts, _steps), do: nil
  defp owner_of_parent(ppid, parents, counts, steps), do: owner(ppid, parents, counts, steps - 1)

  defp local?(%{recovery_claim: %{execution_class: class}}, _adapter), do: class == :local_process
  defp local?(_session, adapter), do: Adapter.execution_class(adapter) == :local_process

  defp linux?, do: match?({:unix, :linux}, :os.type())

  defp ram do
    case MemoryProbe.host_sample() do
      {:ok, %{available_bytes: available, total_bytes: total}} ->
        %{used: total - available, total: total, available: available}

      _ ->
        nil
    end
  end

  defp load do
    if linux?() do
      case File.read("/proc/loadavg") do
        {:ok, content} -> parse_loadavg(content, logical_cores())
        _ -> nil
      end
    end
  end

  # `:online_processors` is not a valid system-info item and raises.
  defp logical_cores do
    case :erlang.system_info(:logical_processors_available) do
      cores when is_integer(cores) and cores > 0 -> cores
      _ -> schedulers_fallback()
    end
  rescue
    _ -> schedulers_fallback()
  end

  defp schedulers_fallback do
    case System.schedulers_online() do
      cores when is_integer(cores) and cores > 0 -> cores
      _ -> 1
    end
  end

  defp disk do
    case command("df", ["-P", "-k", Application.app_dir(:cympho)]) do
      {:ok, output} -> parse_df(output)
      :error -> nil
    end
  end

  defp ps_snapshot do
    case command("ps", ["-A", "-o", "pid=,ppid=,rss="]) do
      {:ok, output} -> parse_ps(output)
      :error -> :error
    end
  end

  # At most one helper per executable. One that outlives the wait keeps its
  # name until the command really exits, so a stalled `df` is skipped rather
  # than stacked, and nothing is signalled.
  @doc false
  def command(executable, args, timeout \\ @command_timeout_ms) do
    name = Module.concat(__MODULE__, executable)

    {helper, monitor} =
      spawn_monitor(fn ->
        exit(if register(name), do: {:done, run(executable, args)}, else: :busy)
      end)

    receive do
      {:DOWN, ^monitor, :process, ^helper, {:done, {output, 0}}} -> {:ok, output}
      {:DOWN, ^monitor, :process, ^helper, _failed_or_busy} -> :error
    after
      timeout ->
        Process.demonitor(monitor, [:flush])
        :error
    end
  end

  defp register(name) do
    Process.register(self(), name)
  rescue
    ArgumentError -> false
  end

  defp run(executable, args) do
    System.cmd(executable, args, env: [{"LC_ALL", "C"}], stderr_to_stdout: true)
  rescue
    _ -> :error
  end

  defp ps_row(line) do
    with [pid, ppid, rss] <- String.split(line),
         [pid, ppid, rss] when is_integer(pid) and is_integer(ppid) and is_integer(rss) <-
           Enum.map([pid, ppid, rss], &non_negative/1) do
      {pid, ppid, rss}
    else
      _ -> nil
    end
  end

  defp kib(value), do: non_negative(value) * 1024

  defp non_negative(value) do
    case Integer.parse(value) do
      {integer, ""} when integer >= 0 -> integer
      _ -> nil
    end
  end
end
