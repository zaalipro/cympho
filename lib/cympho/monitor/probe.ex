defmodule Cympho.Monitor.Probe do
  @moduledoc """
  Passive, read-only host and agent memory readings for the operator monitor.

  One sample reads host RAM, the application volume (`df -P -k`), BEAM
  allocated bytes, and the resident memory of launched local agent CLIs. An
  agent's bytes are the RSS of the single OS process its registered adapter
  worker opened as a Port, plus that process's descendants, from one `ps`
  snapshot. Anything ambiguous or not yet launched is `nil`, never zero.
  `runtimes` names the local harness each such agent's worker runs, which a
  runtime-profile fallback can make differ from the agent's configuration.
  Nothing is signalled, and no PID, token, path or command leaves this module.
  """

  alias Cympho.AdapterSessions
  alias Cympho.Adapters.Adapter
  alias Cympho.RuntimeAdmission.MemoryProbe

  @command_timeout_ms 2_000

  @spec sample() :: map()
  def sample do
    {agents, active, runtimes} = measure(AdapterSessions.active_sessions())

    %{
      at: DateTime.utc_now() |> DateTime.truncate(:second),
      ram: ram(),
      disk: disk(),
      app_ram: :erlang.memory(:total),
      agents: agents,
      active: active,
      runtimes: runtimes
    }
  end

  @doc false
  def measure({:ok, sessions}) do
    workers =
      for %{pid: pid} = session <- sessions,
          {company_id, agent_id, adapter} <- [AdapterSessions.monitor_tag(pid)],
          do: {pid, session, {company_id, agent_id}, {company_id, adapter}}

    active = Enum.frequencies_by(workers, &elem(&1, 3))

    local =
      for {pid, session, agent_key, {_company_id, adapter}} <- workers,
          local?(session, adapter),
          do: {pid, agent_key, launched_root(pid, session), adapter}

    # One harness per agent; two different local ones keep the lower atom, so it is stable.
    runtimes =
      Enum.reduce(local, %{}, fn {_pid, agent_key, _root, adapter}, acc ->
        Map.update(acc, agent_key, adapter, &min(&1, adapter))
      end)

    roots = for {pid, _agent_key, root, _adapter} <- local, do: {pid, root && elem(root, 1)}
    snapshot = if Enum.any?(local, &elem(&1, 2)), do: ps_snapshot(), else: :error
    bytes = attribute(roots, snapshot)

    agents =
      Enum.reduce(local, %{}, fn {pid, agent_key, root, _adapter}, acc ->
        # The port must still be the same open process after the snapshot.
        value = if root && port_root(pid) == root, do: bytes[pid]
        Map.update(acc, agent_key, value, &add(&1, value))
      end)

    {agents, active, runtimes}
  end

  def measure(_unavailable), do: {%{}, nil, %{}}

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

  # Only after the worker acknowledged its Port launch.
  defp launched_root(pid, %{recovery_claim: %{start_pending?: false}}), do: port_root(pid)
  defp launched_root(_pid, _session), do: nil

  defp port_root(pid) do
    with {:links, links} <- Process.info(pid, :links),
         [port] <-
           for(p <- links, is_port(p), Port.info(p, :connected) == {:connected, pid}, do: p),
         {:os_pid, os_pid} when is_integer(os_pid) <- Port.info(port, :os_pid) do
      {port, os_pid}
    else
      _ -> nil
    end
  end

  defp add(nil, _value), do: nil
  defp add(_total, nil), do: nil
  defp add(total, value), do: total + value

  defp ram do
    case MemoryProbe.host_sample() do
      {:ok, %{available_bytes: available, total_bytes: total}} ->
        %{used: total - available, total: total, available: available}

      _ ->
        nil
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
