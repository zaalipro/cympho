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
  """

  import Ecto.Query

  alias Cympho.Adapters.{Adapter, Registry}
  alias Cympho.Agents.Agent
  alias Cympho.Monitor.Sampler
  alias Cympho.Orchestrator.Dispatcher
  alias Cympho.Repo

  @stale_after_seconds 90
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

  @doc "Reads samples and agent rows for one company."
  def read(company_id, interval) when is_binary(company_id) and interval in [:minute, :hour] do
    build(
      company_agents(company_id),
      Sampler.read(company_id, interval),
      Dispatcher.enabled?(),
      DateTime.utc_now()
    )
  end

  @doc """
  Pure form of `read/2`: `agents` are maps with `:id`, `:name`, `:adapter`
  and `:created_by_agent_id`; `sampled` is a `Sampler.read/2` result.
  """
  def build(agents, %{current: current, history: history}, enabled?, now) do
    %{
      current: current,
      history: history,
      agents: agent_rows(agents, current, history),
      enabled?: enabled?,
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
    agents =
      Enum.map(agents, fn agent ->
        adapter = agent.adapter || Registry.default_adapter()
        Map.merge(agent, %{adapter: adapter, remote?: remote?(adapter)})
      end)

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
