defmodule Cympho.Monitor do
  @moduledoc """
  Operator read model for the Monitor page.

  Joins the company's agents with the node-local `Cympho.Monitor.Sampler`
  readings and an optional storage inventory. Subagents roll up into the
  agent that created them (`created_by_agent_id`), summed per sample so a
  parent counts every descendant once. Remote (gateway) agents and missing
  readings stay `nil`; nothing unmeasured is reported as zero.

  A sample counts an agent as local when its configured adapter runs locally
  or when the sample saw it running a local harness (`runtimes`), as after a
  runtime-profile fallback from a gateway. So local history survives a change
  of configuration, and a row's `runtime` is the local harness it runs now.

  `live/5` is the flat, per-agent view behind the Monitor page's live list:
  every roster agent's own reading (never rolled up into its creator), its
  newest runtime and a plain status. `read/2` reports `:enabled?` from
  `Cympho.Chat.runs_enabled?/0` (which also covers a web-only release) and
  `:local_ready?` from the local sandbox prerequisite, plus the `:roster`
  `live/5` consumes.
  """

  import Ecto.Query

  alias Cympho.Adapters.{Adapter, LocalSandbox, Registry}
  alias Cympho.Agents.Agent
  alias Cympho.Chat
  alias Cympho.Monitor.Sampler
  alias Cympho.Repo

  @stale_after_seconds 90
  @live_stale_after_seconds 10
  @harnesses [:claude_code, :codex, :cursor, :process]
  @labels %{
    claude_code: "Claude Code",
    codex: "Codex",
    cursor: "Cursor",
    process: "Process",
    http: "HTTP",
    openai_chat: "OpenAI Chat",
    openclaw: "OpenClaw",
    agrenting: "Agrenting",
    native: "Native agent"
  }

  @doc """
  Reads samples and agent rows for one company.

  `:enabled?` is whether agent runs are on in this release
  (`Cympho.Chat.runs_enabled?/0`: the orchestrator is on and this is not a
  web-only build) and `:local_ready?` is whether local agents could start
  (no sandbox prerequisite missing). `:roster` carries the company's agents
  (with `:remote?`) for `live/5`.
  """
  def read(company_id, interval) when is_binary(company_id) and interval in [:minute, :hour] do
    build(
      company_agents(company_id),
      Sampler.read(company_id, interval),
      Chat.runs_enabled?(),
      DateTime.utc_now()
    )
    |> Map.put(:local_ready?, LocalSandbox.missing_prerequisite() == nil)
  end

  @doc """
  Pure form of `read/2`: `agents` are maps with `:id`, `:name`, `:adapter`
  and `:created_by_agent_id`; `sampled` is a `Sampler.read/2` result. The
  `:roster` is the same agents with `:adapter` resolved and `:remote?` set.
  """
  def build(agents, %{current: current, history: history}, enabled?, now) do
    roster = roster(agents)

    %{
      current: current,
      history: history,
      agents: agent_rows(roster, current, history),
      roster: roster,
      enabled?: enabled?,
      local_ready?: LocalSandbox.missing_prerequisite() == nil,
      stale?: stale?(current, now)
    }
  end

  @doc """
  Adds rolled-up workspace and harness bytes to agent rows and builds one
  row per harness from a `Cympho.Monitor.Storage.scan/1` inventory.
  """
  def storage_rows(%{agents: rows} = data, inventory) do
    workspace? = is_integer(inventory.workspace_bytes)
    harness? = inventory.harness_status == :ok and is_integer(inventory.harness_bytes)

    agents =
      Enum.map(rows, fn row ->
        ids = [row.id | row.children]

        Map.merge(row, %{
          workspace_bytes:
            if(workspace?, do: file_bytes(inventory.by_agent, ids, :workspace_bytes)),
          harness_bytes: if(harness?, do: file_bytes(inventory.by_agent, ids, :harness_bytes))
        })
      end)

    names = Map.new(rows, &{&1.id, &1.name})
    active = get_in(data, [:current, :active])
    # Harnesses running now only through a fallback are listed too.
    running = for {adapter, _count} <- active || %{}, Map.has_key?(@labels, adapter), do: adapter

    harnesses =
      (@harnesses ++ Enum.map(rows, & &1.adapter) ++ running)
      |> Enum.uniq()
      |> Enum.map(&harness_row(&1, inventory, active, names))

    %{agents: agents, harnesses: harnesses}
  end

  @doc "Human label for an adapter atom."
  def label(adapter) do
    Map.get_lazy(@labels, adapter, fn -> adapter |> to_string() |> String.replace("_", " ") end)
  end

  @live_status_group %{
    running: 0,
    starting: 0,
    no_reading: 0,
    no_process: 1,
    elsewhere: 2,
    native: 2,
    off: 2
  }

  @doc """
  Builds the flat live list from a `read/2` `:roster` and a
  `Cympho.Monitor.Sampler.live/2` result, with `now` as the current time:

      live(roster, live, now, enabled?, local_ready?)

  Returns `%{at, stale?, agents: [row]}`. Each row is the agent's own reading
  (never rolled up into its creator): `:id`, `:name`, `:adapter`, `:runtime`
  (the local harness the newest reading ran it on; when a gateway runs on a
  local fallback `runtime` is that harness and the status is `:running`),
  `:hired_by` (its creator's name, or nil), `:status`, `:ram` (its own bytes,
  or nil when unmeasured), `:starting` (its starting worker count), `:points`
  (the 60-slot live series of its own timestamped readings, `value` nil
  where absent or unmeasured) and `:active` (always nil: the sample's
  adapter-wide count cannot be attributed to one agent, so it never
  decides a row).

  Statuses: `:running`, `:starting`, `:no_reading` (a local worker is present
  but its tree could not be read, or the newest reading was taken while the
  worker ledger was unavailable), `:no_process` (a local agent with no
  worker), `:elsewhere` (a gateway agent), `:native` (inside Cympho, never
  measured) and `:off` (runs are off, or a missing bubblewrap for a local
  agent). Gateway classification is
  `Adapter.execution_class/1` (a registered `:mock` is a gateway and an
  unregistered custom adapter is local); native is checked first.

  Order is group (:running/:starting/:no_reading, then :no_process, then the
  rest), then name, then id, so rows do not jump as byte values change.
  `:at` is the newest live reading's time and `:stale?` is true when it is
  more than #{@live_stale_after_seconds} seconds old (or absent).
  """
  @spec live([map()], map(), DateTime.t(), boolean(), boolean()) :: map()
  def live(roster, live, now, enabled?, local_ready?)
      when is_list(roster) and is_map(live) and is_boolean(enabled?) and
             is_boolean(local_ready?) do
    raw_points = Map.get(live, :points) || []
    points = live_points(raw_points)
    at = Map.get(live, :at)
    newest = List.last(raw_points)
    names = Map.new(roster, &{&1.id, &1.name})

    agents =
      roster
      |> Enum.map(&live_row(&1, points, newest, enabled?, local_ready?, names))
      |> Enum.sort_by(&live_sort_key/1)

    %{at: at, stale?: live_stale?(at, now), agents: agents}
  end

  defp live_sort_key(row),
    do: {Map.fetch!(@live_status_group, row.status), to_string(row.name), row.id}

  defp live_stale?(%DateTime{} = at, %DateTime{} = now),
    do: DateTime.diff(now, at) > @live_stale_after_seconds

  defp live_stale?(_at, _now), do: true

  defp live_row(agent, points, newest, enabled?, local_ready?, names) do
    %{id: id, name: name, adapter: adapter} = agent
    remote? = agent[:remote?] == true
    runtime = newest && newest[:runtimes] && newest.runtimes[id]

    own? =
      is_map(newest) and is_map(newest[:agents]) and
        Map.has_key?(newest.agents, id)

    ram = if own?, do: newest.agents[id], else: nil
    starting = count_at(newest, :starting, id)
    points_series = Enum.map(points, &live_point(&1, agent))

    base = %{
      id: id,
      name: name,
      adapter: adapter,
      runtime: runtime,
      hired_by: hired_by(agent, names),
      ram: ram,
      starting: starting,
      points: points_series,
      active: nil
    }

    status_opts = %{
      ledger?: is_map(newest) and Map.get(newest, :ledger?) == false,
      adapter: adapter,
      remote?: remote?,
      runtime: runtime,
      ram: ram,
      own?: own?,
      starting: starting,
      enabled?: enabled?,
      local_ready?: local_ready?
    }

    Map.put(base, :status, live_status(status_opts))
  end

  defp count_at(nil, _key, _id), do: 0
  defp count_at(point, key, id), do: (point[key] || %{})[id] || 0

  defp hired_by(%{created_by_agent_id: creator}, names) when is_binary(creator),
    do: Map.get(names, creator)

  defp hired_by(_agent, _names), do: nil

  # One point of an agent's live series, timestamped: its own measured
  # bytes, or nil where it was absent or unmeasured (never a roll-up into
  # its creator). A point taken while the worker ledger was unavailable
  # (`ledger?: false`) proves nothing about this agent: value nil.
  defp live_point(%{at: at} = point, agent) do
    %{at: at, value: live_value_at(point, agent)}
  end

  defp live_value_at(%{ledger?: false}, _agent), do: nil

  defp live_value_at(point, %{id: id} = agent) do
    if local_point?(agent, point), do: get_in(point, [:agents, id])
  end

  defp local_point?(%{remote?: false}, _point), do: true

  defp local_point?(agent, point),
    do: (point[:runtimes] && point.runtimes[agent.id]) != nil

  defp live_status(%{adapter: :native, enabled?: true}), do: :native
  defp live_status(%{adapter: :native}), do: :off
  defp live_status(%{enabled?: false}), do: :off

  # A gateway agent reads as running elsewhere from its configuration alone:
  # the adapter-wide active count cannot be attributed to one agent, so it
  # never decides a single row.
  defp live_status(%{remote?: true, runtime: nil}), do: :elsewhere
  # A local-fallback gateway agent still needs the sandbox to run here.
  defp live_status(%{remote?: true, local_ready?: false}), do: :off

  defp live_status(%{local_ready?: false}), do: :off

  defp live_status(%{ram: ram, own?: own?, starting: starting, ledger?: ledger?}) do
    cond do
      is_integer(ram) -> :running
      ledger? -> :no_reading
      starting > 0 -> :starting
      own? -> :no_reading
      true -> :no_process
    end
  end

  # Sample points pass through untouched, timestamps and all; anything else
  # becomes an empty slot so the series stays aligned with the samples.
  defp live_points(points) do
    Enum.map(points, fn
      %{at: %DateTime{}} = point -> point
      _point -> %{at: nil, value: nil}
    end)
  end

  defp roster(agents) do
    Enum.map(agents, fn agent ->
      adapter = agent.adapter || Registry.default_adapter()
      Map.merge(agent, %{adapter: adapter, remote?: remote?(adapter)})
    end)
  end

  defp company_agents(company_id) do
    Agent
    |> where([a], a.company_id == ^company_id)
    |> select([a], %{
      id: a.id,
      name: a.name,
      adapter: a.adapter,
      created_by_agent_id: a.created_by_agent_id
    })
    |> Repo.all()
  end

  defp stale?(%{at: %DateTime{} = at}, now), do: DateTime.diff(now, at) > @stale_after_seconds
  defp stale?(_current, _now), do: true

  # Agent tree and RAM rollups

  defp agent_rows(agents, current, history) do
    by_id = Map.new(agents, &{&1.id, &1})

    {children, roots} =
      Enum.split_with(agents, fn %{id: id, created_by_agent_id: by} ->
        by != id and Map.has_key?(by_id, by)
      end)

    kids = Enum.group_by(children, & &1.created_by_agent_id, & &1.id)

    # Roots first; agents left over hang off a creator cycle, which is entered
    # at the first agent on the cycle above them, so each appears exactly once.
    {trees, _seen} =
      Enum.flat_map_reduce(
        Enum.map(roots, & &1.id) ++ Enum.sort(Enum.map(children, & &1.id)),
        MapSet.new(),
        fn id, seen ->
          if MapSet.member?(seen, id),
            do: {[], seen},
            else: grow(cycle_entry(id, by_id, MapSet.new()), seen, kids)
        end
      )

    samples = history ++ [current]

    trees
    |> Enum.map(&totals(&1, by_id, samples))
    |> sort_nodes()
    |> Enum.flat_map(&flatten(&1, nil, 0))
  end

  # Follows creators upward until one repeats (that agent is on the cycle) or
  # the creator is outside the company (a root stays its own entry).
  defp cycle_entry(id, by_id, path) do
    creator = by_id[id].created_by_agent_id

    cond do
      MapSet.member?(path, id) -> id
      Map.has_key?(by_id, creator) -> cycle_entry(creator, by_id, MapSet.put(path, id))
      true -> id
    end
  end

  defp grow(id, seen, kids) do
    if MapSet.member?(seen, id) do
      {[], seen}
    else
      {subtrees, seen} =
        Enum.flat_map_reduce(Map.get(kids, id, []), MapSet.put(seen, id), &grow(&1, &2, kids))

      {[{id, subtrees}], seen}
    end
  end

  defp totals({id, subtrees}, by_id, samples) do
    agent = Map.fetch!(by_id, id)
    subs = Enum.map(subtrees, &totals(&1, by_id, samples))
    own = Enum.map(samples, &measure(agent, &1))
    rolled = Enum.reduce(subs, own, &Enum.zip_with(&1.rolled, &2, fn a, b -> add(a, b) end))

    # A sample where this agent ran remotely has no value of its own to show.
    shown =
      Enum.zip_with(samples, rolled, fn sample, total ->
        if local_in?(agent, sample), do: value(total)
      end)

    {series, [now]} = Enum.split(shown, -1)
    current = List.last(samples)

    %{
      agent: Map.put(agent, :runtime, runtime(agent, current)),
      subs: subs,
      rolled: rolled,
      ram: now,
      series: series
    }
  end

  defp measure(%{id: id} = agent, %{agents: readings} = sample) when is_map(readings) do
    with true <- local_in?(agent, sample),
         {:ok, bytes} when is_integer(bytes) and bytes >= 0 <- Map.fetch(readings, id) do
      bytes
    else
      {:ok, _unmeasured} -> :unknown
      _remote_or_absent -> :absent
    end
  end

  defp measure(_agent, _sample), do: :absent

  # Configured to run locally, or seen running a local harness in this sample.
  defp local_in?(%{remote?: false}, _sample), do: true
  defp local_in?(agent, sample), do: runtime(agent, sample) != nil

  defp runtime(%{id: id}, %{runtimes: runtimes}) when is_map(runtimes), do: runtimes[id]
  defp runtime(_agent, _sample), do: nil

  defp add(:unknown, _b), do: :unknown
  defp add(_a, :unknown), do: :unknown
  defp add(:absent, b), do: b
  defp add(a, :absent), do: a
  defp add(a, b), do: a + b

  defp value(bytes) when is_integer(bytes), do: bytes
  defp value(_unknown_or_absent), do: nil

  defp sort_nodes(nodes) do
    Enum.sort_by(nodes, fn %{agent: agent, ram: ram} ->
      {if(ram, do: 0, else: 1), -(ram || 0), to_string(agent.name), agent.id}
    end)
  end

  defp flatten(node, parent_id, depth) do
    agent = node.agent
    below = node.subs |> sort_nodes() |> Enum.flat_map(&flatten(&1, agent.id, depth + 1))
    measured = Enum.reject(node.series, &is_nil/1)

    row = %{
      id: agent.id,
      name: agent.name,
      adapter: agent.adapter,
      parent_id: parent_id,
      depth: depth,
      children: Enum.map(below, & &1.id),
      ram: node.ram,
      peak: if(measured == [], do: nil, else: Enum.max(measured)),
      series: node.series,
      remote?: agent.remote?,
      runtime: agent.runtime
    }

    [row | below]
  end

  defp remote?(adapter), do: Adapter.execution_class(adapter) == :gateway

  # Storage

  defp file_bytes(by_agent, ids, key) do
    Enum.reduce(ids, 0, fn id, sum ->
      case Map.get(by_agent || %{}, id) do
        %{^key => bytes} when is_integer(bytes) -> sum + bytes
        _not_on_disk -> sum
      end
    end)
  end

  defp harness_row(adapter, inventory, active, names) do
    status = harness_status(adapter, inventory)
    homes = if status == :managed, do: inventory.homes, else: []
    eligible = if status == :managed, do: inventory.eligible, else: []
    eligible_set = MapSet.new(eligible)
    measured? = status == :managed

    %{
      adapter: adapter,
      label: label(adapter),
      status: status,
      bytes: if(measured?, do: sum(homes, :bytes)),
      cache_bytes: if(measured?, do: sum(homes, :cache_bytes)),
      session_bytes: if(measured?, do: sum(homes, :session_bytes)),
      session_count: if(measured?, do: sum(homes, :session_count)),
      active: if(is_map(active), do: Map.get(active, adapter, 0)),
      eligible_cache_bytes: sum(eligible, :cache_bytes),
      eligible_session_count: sum(eligible, :session_count),
      eligible_session_bytes: sum(eligible, :session_bytes),
      sessions:
        Enum.map(homes, fn home ->
          Map.merge(home, %{
            agent_name: Map.get(names, home.agent_id),
            eligible?: MapSet.member?(eligible_set, home)
          })
        end)
    }
  end

  # Only Claude Code keeps a retained, Cympho-managed home; other local
  # harnesses run with disposable homes and gateway adapters run elsewhere.
  defp harness_status(:claude_code, %{harness_status: :ok}), do: :managed
  defp harness_status(:claude_code, _inventory), do: :unavailable

  defp harness_status(:native, _inventory), do: :in_process

  defp harness_status(adapter, _inventory),
    do: if(remote?(adapter), do: :remote, else: :temporary)

  defp sum(entries, key), do: Enum.reduce(entries, 0, &(Map.fetch!(&1, key) + &2))
end
