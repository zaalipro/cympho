defmodule Cympho.Monitor.Sampler do
  @moduledoc """
  Keeps a short in-memory history of host readings for the operator Monitor.

  A tick runs every 2 seconds, scheduled with `Process.send_after` only after
  the previous tick finishes, so ticks never stack up behind a slow probe.
  When the full interval (10 seconds by default) has passed since the last
  full sample, the tick takes a full `Cympho.Monitor.Probe.sample/0` (host
  and agents); otherwise it takes an agents-only sample. Every tick runs in a
  single supervised task with a timeout.

  The latest full sample per minute (last 60) and per hour (last 24) is kept
  on this node only, with each sample's own time; history restarts on reboot
  and nothing touches the database. Every agents reading also goes into a
  60-slot list covering the last 2 minutes, and after each store the sampler
  broadcasts `{:monitor_live, at}` — the timestamp only — on the
  `"monitor:live"` topic, so pages can re-read the public-facing `live/2`
  view from ETS without any database query.

  Reads go straight to a protected ETS table, so a slow probe never blocks a
  reader, and an absent sampler reads as empty.
  """

  use GenServer

  require Logger

  @every 10_000
  @live_every 2_000
  @live_slots 60
  @timeout 5_000
  @windows %{minute: {60, 60}, hour: {3600, 24}}
  @empty %{current: nil, history: []}
  @empty_live %{at: nil, points: []}
  @topic "monitor:live"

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

  @doc """
  Returns `%{at: DateTime.t() | nil, points: [sample]}` for one company: the
  agents-only readings of the last 2 minutes, oldest first, each already
  scoped to the company (`agents`, `active` and `runtimes` keyed by agent and
  adapter). `at` is the newest kept reading's time, or nil when there is
  none. An absent sampler reads as empty. Relayed samples carry `ledger?`:
  false when the worker ledger was unavailable, so an empty `agents` map then
  is unknown, not evidence that nothing runs.
  """
  def live(company_id, server \\ __MODULE__)

  def live(company_id, server) when is_binary(company_id) and is_atom(server) do
    case :ets.lookup(server, :live) do
      [{:live, recent}] when recent != [] -> live_view(recent, company_id)
      _ -> @empty_live
    end
  rescue
    ArgumentError -> @empty_live
  end

  def live(_company_id, _server), do: @empty_live

  @doc """
  Subscribes the caller to live readings: each store broadcasts
  `{:monitor_live, at}` on the `"monitor:live"` topic, carrying only the
  newest reading's timestamp. The topic is node-local, like the sampler.
  """
  @spec subscribe() :: :ok
  def subscribe do
    Phoenix.PubSub.subscribe(Cympho.PubSub, @topic)
  end

  @impl true
  def init(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    :ets.new(name, [:named_table, :protected, read_concurrency: true])

    state = %{
      table: name,
      probe: Keyword.get(opts, :probe, &Cympho.Monitor.Probe.sample/0),
      live_probe: Keyword.get(opts, :live_probe, &Cympho.Monitor.Probe.agents_sample/0),
      every: Keyword.get(opts, :every, @every),
      live_every: Keyword.get(opts, :live_every, @live_every),
      timeout: Keyword.get(opts, :timeout, @timeout),
      buckets: %{minute: %{}, hour: %{}},
      recent: [],
      last_full: nil,
      healthy?: true
    }

    {:ok, state, {:continue, :tick}}
  end

  @impl true
  def handle_continue(:tick, state), do: {:noreply, tick(state)}

  @impl true
  def handle_info(:tick, state), do: {:noreply, tick(state)}
  # Any other message is ignored: the pending :tick timer already armed by
  # the previous tick stays the only one.
  def handle_info(_message, state), do: {:noreply, state}

  # One timer, rescheduled after each tick finishes: a slow probe delays the
  # next tick instead of stacking ticks up behind it.
  defp tick(state) do
    now = System.monotonic_time(:millisecond)

    full? =
      state.last_full == nil or
        now - state.last_full >= state.every

    state = sample(state, full?)
    schedule(state, state)
  end

  defp schedule(_state, next) do
    Process.send_after(self(), :tick, next.live_every)
    next
  end

  # One probe at a time: the sampler waits for it, bounded by the timeout,
  # while readers keep using the table.
  defp sample(state, full?) do
    probe = if full?, do: state.probe, else: state.live_probe
    task = Task.Supervisor.async_nolink(Cympho.TaskSupervisor, fn -> run(probe) end)

    case Task.yield(task, state.timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, reading}} -> store(state, normalize(reading), full?)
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

  defp store(state, nil, _full?), do: unavailable(state, :invalid)

  defp store(state, sample, full?) do
    buckets =
      if full? do
        Map.new(state.buckets, fn {interval, kept} -> {interval, put(kept, interval, sample)} end)
      else
        state.buckets
      end

    recent = push_recent(state.recent, sample)

    :ets.insert(state.table, {:live, recent})
    if full?, do: :ets.insert(state.table, {:buckets, buckets})

    broadcast(sample.at)

    %{
      state
      | buckets: buckets,
        recent: recent,
        last_full: if(full?, do: System.monotonic_time(:millisecond), else: state.last_full),
        healthy?: true
    }
  end

  # The live list is newest-first, capped at 60 slots and trimmed to the
  # 2 minutes ending at the newest reading: older readings go, and so do
  # readings ahead of the clock (a clock moved back drops them).
  defp push_recent(recent, sample) do
    # Chronological comparison, never struct term order: DateTime terms sort
    # by day before month/year, so a plain `>` would drop the whole window
    # at every month or year boundary.
    kept =
      recent
      |> Enum.reject(fn %{at: at} ->
        DateTime.compare(at, sample.at) == :gt or DateTime.diff(sample.at, at) >= 120
      end)
      |> Enum.take(@live_slots - 1)

    [sample | kept]
  end

  defp broadcast(at) do
    Phoenix.PubSub.local_broadcast(Cympho.PubSub, @topic, {:monitor_live, at})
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
      load: reading[:load],
      app_ram: reading[:app_ram],
      agents: if(is_map(reading[:agents]), do: reading.agents, else: %{}),
      active: if(is_map(reading[:active]), do: reading.active, else: nil),
      runtimes: if(is_map(reading[:runtimes]), do: reading.runtimes, else: %{}),
      starting: if(is_map(reading[:starting]), do: reading.starting, else: %{}),
      ledger?: reading[:ledger?] != false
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
      load: nil,
      app_ram: nil,
      agents: %{},
      active: nil,
      runtimes: %{},
      starting: %{},
      ledger?: false
    }
  end

  # Stored readings are newest-first; the live view is chronological and
  # scoped to one company.
  defp live_view(recent, company_id) do
    points =
      recent
      |> Enum.reverse()
      |> Enum.map(&scope(&1, company_id))

    [%{at: at} | _] = Enum.reverse(points)
    %{at: at, points: points}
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
          ),
        starting:
          for(
            {{^company_id, agent_id}, count} <- starting_of(sample),
            into: %{},
            do: {agent_id, count}
          )
    }
  end

  defp starting_of(%{starting: starting}) when is_map(starting), do: starting
  defp starting_of(_sample), do: %{}
end
