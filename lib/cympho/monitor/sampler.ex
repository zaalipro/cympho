defmodule Cympho.Monitor.Sampler do
  @moduledoc """
  Keeps a short in-memory history of host readings for the operator Monitor.

  Every 10 seconds one `Cympho.Monitor.Probe.sample/0` runs in a single
  supervised task with a timeout. The latest sample per minute (last 60) and
  per hour (last 24) is kept on this node only, with each sample's own time;
  history restarts on reboot and nothing touches the database.

  Reads go straight to a protected ETS table, so a slow probe never blocks a
  reader, and an absent sampler reads as empty.
  """

  use GenServer

  require Logger

  @every 10_000
  @timeout 5_000
  @windows %{minute: {60, 60}, hour: {3600, 24}}
  @empty %{current: nil, history: []}

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Returns `%{current: sample | nil, history: [sample]}` for one company.

  `interval` is `:minute` or `:hour`. History is chronological, from the oldest
  to the newest kept bucket, with a placeholder of nil readings for each empty
  bucket between them. Agents, active adapters and the local harness each agent
  ran (`runtimes`) are limited to the company.
  """
  def read(company_id, interval, server \\ __MODULE__)

  def read(company_id, interval, server)
      when is_binary(company_id) and is_map_key(@windows, interval) and is_atom(server) do
    case :ets.lookup(server, :buckets) do
      [{:buckets, buckets}] -> view(buckets, interval, company_id)
      _ -> @empty
    end
  rescue
    ArgumentError -> @empty
  end

  def read(_company_id, _interval, _server), do: @empty

  @impl true
  def init(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    :ets.new(name, [:named_table, :protected, read_concurrency: true])
    {:ok, _ref} = :timer.send_interval(Keyword.get(opts, :every, @every), :tick)

    state = %{
      table: name,
      probe: Keyword.get(opts, :probe, &Cympho.Monitor.Probe.sample/0),
      timeout: Keyword.get(opts, :timeout, @timeout),
      buckets: %{minute: %{}, hour: %{}},
      healthy?: true
    }

    {:ok, state, {:continue, :tick}}
  end

  @impl true
  def handle_continue(:tick, state), do: {:noreply, sample(state)}

  @impl true
  def handle_info(:tick, state), do: {:noreply, sample(state)}
  def handle_info(_message, state), do: {:noreply, state}

  # One probe at a time: the sampler waits for it, bounded by the timeout,
  # while readers keep using the table.
  defp sample(state) do
    probe = state.probe
    task = Task.Supervisor.async_nolink(Cympho.TaskSupervisor, fn -> run(probe) end)

    case Task.yield(task, state.timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, reading}} -> store(state, normalize(reading))
      {:ok, :crashed} -> unavailable(state, :crashed)
      {:exit, _reason} -> unavailable(state, :crashed)
      nil -> unavailable(state, :timeout)
    end
  end

  # A failing probe returns :crashed instead of ending the task, whose crash
  # report would log the raw error and stacktrace on every tick.
  defp run(probe) do
    {:ok, probe.()}
  catch
    _kind, _reason -> :crashed
  end

  defp store(state, nil), do: unavailable(state, :invalid)

  defp store(state, sample) do
    buckets =
      Map.new(state.buckets, fn {interval, kept} -> {interval, put(kept, interval, sample)} end)

    :ets.insert(state.table, {:buckets, buckets})
    %{state | buckets: buckets, healthy?: true}
  end

  # Logged once per outage, by reason only: never the raw failure.
  defp unavailable(state, reason) do
    if state.healthy? do
      Logger.warning("monitor sample unavailable", component: "monitor_sampler", reason: reason)
    end

    %{state | healthy?: false}
  end

  defp normalize(%{at: %DateTime{} = at} = reading) do
    %{
      at: at,
      ram: reading[:ram],
      disk: reading[:disk],
      app_ram: reading[:app_ram],
      agents: if(is_map(reading[:agents]), do: reading.agents, else: %{}),
      active: if(is_map(reading[:active]), do: reading.active, else: nil),
      runtimes: if(is_map(reading[:runtimes]), do: reading.runtimes, else: %{})
    }
  end

  defp normalize(_reading), do: nil

  # The new sample replaces its bucket. Buckets outside the window that ends
  # at its bucket are dropped: older ones, and newer ones if the clock went back.
  defp put(kept, interval, sample) do
    {_seconds, count} = @windows[interval]
    key = bucket(sample.at, interval)

    kept
    |> Map.reject(fn {old, _sample} -> old <= key - count or old > key end)
    |> Map.put(key, sample)
  end

  defp bucket(at, interval) do
    {seconds, _count} = @windows[interval]
    Integer.floor_div(DateTime.to_unix(at), seconds)
  end

  defp view(%{minute: minutes, hour: hours}, interval, company_id) do
    kept = if interval == :minute, do: minutes, else: hours

    %{
      current: latest(minutes, company_id),
      history: kept |> history(interval) |> Enum.map(&scope(&1, company_id))
    }
  end

  defp latest(minutes, _company_id) when minutes == %{}, do: nil

  defp latest(minutes, company_id) do
    minutes |> Enum.max_by(&elem(&1, 0)) |> elem(1) |> scope(company_id)
  end

  defp history(kept, _interval) when kept == %{}, do: []

  defp history(kept, interval) do
    {seconds, _count} = @windows[interval]
    {first, last} = kept |> Map.keys() |> Enum.min_max()
    for key <- first..last//1, do: Map.get_lazy(kept, key, fn -> gap(key * seconds) end)
  end

  defp gap(unix) do
    %{
      at: DateTime.from_unix!(unix),
      ram: nil,
      disk: nil,
      app_ram: nil,
      agents: %{},
      active: nil,
      runtimes: %{}
    }
  end

  defp scope(sample, company_id) do
    %{
      sample
      | agents:
          for({{^company_id, agent_id}, bytes} <- sample.agents, into: %{}, do: {agent_id, bytes}),
        active:
          sample.active &&
            for({{^company_id, adapter}, count} <- sample.active, into: %{}, do: {adapter, count}),
        runtimes:
          for(
            {{^company_id, agent_id}, adapter} <- sample.runtimes,
            into: %{},
            do: {agent_id, adapter}
          )
    }
  end
end
