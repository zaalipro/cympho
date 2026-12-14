defmodule Cympho.Native.Broker do
  @moduledoc """
  Holds each active Native run outside sagents, keyed by server id, under an
  owner token; watches workers, command runners and the sagents registry;
  records the live AgentSupervisor generation and the main model's last
  provider response; and owns the forced stop of a generation.
  """

  use GenServer

  require Logger

  alias Cympho.HeartbeatEngine
  alias Cympho.Native.{Run, Usage}
  alias Sagents.{AgentServer, AgentSupervisor}

  @runs :cympho_native_runs
  @generations :cympho_native_generations
  @responses :cympho_native_responses
  @stopped "The run was stopped; the tool was not run."

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @spec open(Run.t(), pid()) :: {:ok, reference()} | {:error, :busy | :unavailable}
  def open(%Run{} = run, worker) when is_pid(worker),
    do: GenServer.call(__MODULE__, {:open, run, worker})

  @spec active(String.t()) :: {:ok, Run.t()} | {:error, :revoked}
  def active(server_id) do
    case lookup(@runs, server_id) do
      %{revoked?: false, run: run} -> {:ok, run}
      _ -> {:error, :revoked}
    end
  end

  @spec run(String.t()) :: Run.t() | nil
  def run(server_id) do
    case lookup(@runs, server_id) do
      %{run: run} -> run
      nil -> nil
    end
  end

  @spec with_run(String.t(), (Run.t() -> result), String.t()) :: result | {:error, String.t()}
        when result: term()
  def with_run(server_id, fun, message \\ @stopped) do
    case active(server_id) do
      {:ok, run} -> fun.(run)
      _ -> {:error, message}
    end
  end

  @spec revoke(String.t(), reference()) :: :ok
  def revoke(server_id, owner), do: GenServer.call(__MODULE__, {:revoke, server_id, owner})

  @spec close(String.t(), reference()) :: :ok
  def close(server_id, owner), do: GenServer.call(__MODULE__, {:close, server_id, owner})

  @spec add_runner(String.t(), reference(), pid()) :: :ok | {:error, :revoked}
  def add_runner(server_id, owner, pid),
    do: GenServer.call(__MODULE__, {:add_runner, server_id, owner, pid})

  @spec remove_runner(String.t(), pid()) :: :ok
  def remove_runner(server_id, pid),
    do: GenServer.call(__MODULE__, {:remove_runner, server_id, pid})

  @spec stop_runners(String.t(), reference()) :: [pid()]
  def stop_runners(server_id, owner),
    do: GenServer.call(__MODULE__, {:stop_runners, server_id, owner})

  @spec put_generation(String.t(), reference(), %{
          sup: pid(),
          server: pid(),
          server_fingerprint: String.t()
        }) :: :ok | {:error, :revoked}
  def put_generation(server_id, owner, generation),
    do: GenServer.call(__MODULE__, {:put_generation, server_id, owner, generation})

  @spec generation(String.t()) ::
          %{
            owner: reference(),
            sup: pid(),
            server: pid(),
            server_fingerprint: String.t(),
            stale?: boolean()
          }
          | nil
  def generation(server_id), do: lookup(@generations, server_id)

  @spec mark_stale(String.t(), reference()) :: :ok
  def mark_stale(server_id, owner),
    do: GenServer.call(__MODULE__, {:mark_stale, server_id, owner})

  @doc """
  Kills every process of the server id's AgentSupervisor generation, found by
  the retained pids and the registry, and waits for each to exit. Runs in the
  caller.
  """
  @spec force_stop(String.t()) :: :ok
  def force_stop(server_id) do
    retained =
      case generation(server_id) do
        %{sup: sup, server: server} -> [sup, server]
        nil -> []
      end

    registered_sup = found(AgentSupervisor.get_pid(server_id))
    registered_server = found(AgentServer.fetch_pid(server_id))

    sups =
      (Enum.take(retained, 1) ++ registered_sup)
      |> Enum.uniq()
      |> Enum.filter(&Process.alive?/1)

    others =
      (retained ++ registered_sup ++ registered_server ++ Enum.flat_map(sups, &tree_pids/1))
      |> Enum.uniq()

    pids = Enum.uniq(sups ++ others)
    refs = Enum.map(pids, &Process.monitor/1)

    Enum.each(sups, &Process.exit(&1, :kill))
    Enum.each(others -- sups, &Process.exit(&1, :kill))
    Enum.each(refs, &await_down/1)
    :ok
  end

  @spec record_provider_response(
          {String.t(), :main | :helper | :summary},
          {:status, pos_integer()} | {:transport, atom()}
        ) :: :ok
  def record_provider_response(key, value) do
    :ets.insert(@responses, {key, value})
    :ok
  end

  @spec last_provider_response(String.t()) ::
          {:status, pos_integer()} | {:transport, atom()} | nil
  def last_provider_response(server_id), do: lookup(@responses, {server_id, :main})

  @spec active_secrets() :: [String.t()]
  def active_secrets do
    @runs
    |> :ets.tab2list()
    |> Enum.flat_map(fn {_id, %{run: run}} -> run.secrets || [] end)
    |> Enum.uniq()
    |> Enum.sort_by(&String.length/1, :desc)
  rescue
    ArgumentError -> []
  end

  # --- Server ---

  @impl true
  def init(_opts) do
    :ets.new(@runs, [:set, :protected, :named_table, read_concurrency: true])
    :ets.new(@generations, [:set, :protected, :named_table, read_concurrency: true])
    :ets.new(@responses, [:set, :public, :named_table, write_concurrency: true])

    {:ok, watch_registry(%{watching?: false, registry_ref: nil, workers: %{}, monitors: %{}})}
  end

  @impl true
  def handle_call({:open, _run, _worker}, _from, %{watching?: false} = state),
    do: {:reply, {:error, :unavailable}, state}

  def handle_call({:open, run, worker}, _from, state) do
    id = Run.server_id(run)

    if :ets.member(@runs, id) do
      {:reply, {:error, :busy}, state}
    else
      owner = make_ref()

      :ets.insert(
        @runs,
        {id,
         %{
           run: %{run | owner: owner},
           owner: owner,
           worker: worker,
           revoked?: false,
           cleaning?: false,
           runners: MapSet.new()
         }}
      )

      :ets.match_delete(@responses, {{id, :_}, :_})
      ref = Process.monitor(worker)

      state = %{
        state
        | workers: Map.put(state.workers, id, ref),
          monitors: Map.put(state.monitors, ref, {:worker, id})
      }

      {:reply, {:ok, owner}, state}
    end
  end

  def handle_call({:revoke, id, owner}, _from, state) do
    update_owned(@runs, id, owner, &%{&1 | revoked?: true})
    {:reply, :ok, state}
  end

  def handle_call({:close, id, owner}, _from, state) do
    case lookup(@runs, id) do
      %{owner: ^owner} ->
        {ref, workers} = Map.pop(state.workers, id)
        if ref, do: Process.demonitor(ref, [:flush])
        :ets.delete(@runs, id)
        :ets.match_delete(@responses, {{id, :_}, :_})
        {:reply, :ok, %{state | workers: workers, monitors: Map.delete(state.monitors, ref)}}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:add_runner, id, owner, pid}, _from, state) do
    case lookup(@runs, id) do
      %{owner: ^owner, revoked?: false} = entry ->
        :ets.insert(@runs, {id, %{entry | runners: MapSet.put(entry.runners, pid)}})
        ref = Process.monitor(pid)
        {:reply, :ok, %{state | monitors: Map.put(state.monitors, ref, {:runner, id, pid})}}

      _ ->
        {:reply, {:error, :revoked}, state}
    end
  end

  def handle_call({:remove_runner, id, pid}, _from, state) do
    drop_runner(id, pid)
    {:reply, :ok, state}
  end

  def handle_call({:stop_runners, id, owner}, _from, state) do
    case lookup(@runs, id) do
      %{owner: ^owner, runners: runners} ->
        pids = MapSet.to_list(runners)
        Enum.each(pids, &send(&1, {:native_stop, id}))
        {:reply, pids, state}

      _ ->
        {:reply, [], state}
    end
  end

  def handle_call({:put_generation, id, owner, generation}, _from, state) do
    case lookup(@runs, id) do
      %{owner: ^owner, revoked?: false} ->
        entry =
          generation
          |> Map.take([:sup, :server, :server_fingerprint])
          |> Map.merge(%{owner: owner, stale?: false})

        :ets.insert(@generations, {id, entry})
        {:reply, :ok, %{state | monitors: monitor_generation(state.monitors, id, entry.sup)}}

      _ ->
        {:reply, {:error, :revoked}, state}
    end
  end

  def handle_call({:mark_stale, id, owner}, _from, state) do
    update_owned(@generations, id, owner, &%{&1 | stale?: true})
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:watch_registry, state), do: {:noreply, watch_registry(state)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{registry_ref: ref} = state),
    do: {:stop, {:shutdown, :sagents_registry_lost}, state}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {kind, monitors} = Map.pop(state.monitors, ref)
    state = %{state | monitors: monitors}

    case kind do
      {:worker, id} ->
        {:noreply, worker_down(id, state)}

      {:runner, id, pid} ->
        drop_runner(id, pid)
        {:noreply, state}

      {:generation, id, sup} ->
        case lookup(@generations, id) do
          %{sup: ^sup} -> :ets.delete(@generations, id)
          _ -> :ok
        end

        {:noreply, state}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # --- Helpers ---

  # One generation monitor per server id: reuse it for the same supervisor,
  # replace it when the supervisor changes.
  defp monitor_generation(monitors, id, sup) do
    existing =
      Enum.find(monitors, fn {_ref, kind} -> match?({:generation, ^id, _}, kind) end)

    case existing do
      {_ref, {:generation, ^id, ^sup}} ->
        monitors

      {ref, _kind} ->
        Process.demonitor(ref, [:flush])
        monitors |> Map.delete(ref) |> Map.put(Process.monitor(sup), {:generation, id, sup})

      nil ->
        Map.put(monitors, Process.monitor(sup), {:generation, id, sup})
    end
  end

  defp watch_registry(state) do
    case Process.whereis(Sagents.RegistryWatcher) do
      nil ->
        Process.send_after(self(), :watch_registry, 100)
        %{state | watching?: false}

      pid ->
        %{state | watching?: true, registry_ref: Process.monitor(pid)}
    end
  end

  defp worker_down(id, state) do
    state = %{state | workers: Map.delete(state.workers, id)}

    case lookup(@runs, id) do
      %{} = entry ->
        :ets.insert(@runs, {id, %{entry | revoked?: true, cleaning?: true}})
        run = entry.run
        owner = entry.owner

        {:ok, _pid} =
          Task.Supervisor.start_child(Cympho.TaskSupervisor, fn -> cleanup(id, run, owner) end)

        state

      nil ->
        state
    end
  end

  # Cleanup outlives a Broker restart, so it stops the id's tree only while the
  # entry is still this owner's; a replacement run under the same id is left alone.
  defp cleanup(id, run, owner) do
    if still_owner?(id, owner) do
      task =
        Task.Supervisor.async_nolink(Cympho.TaskSupervisor, fn -> AgentServer.cancel(id) end)

      Task.yield(task, 1_200) || Task.shutdown(task, :brutal_kill)
    end

    if still_owner?(id, owner), do: force_stop(id)

    # Runners include an in-flight start task; once it is gone, stop anything
    # it started before it saw the revocation.
    id
    |> stop_runners(owner)
    |> Enum.map(&Process.monitor/1)
    |> Enum.each(&await_down/1)

    if still_owner?(id, owner), do: force_stop(id)

    try do
      persist_usage(run)
    after
      close(id, owner)
    end
  end

  defp still_owner?(id, owner), do: match?(%{owner: ^owner}, lookup(@runs, id))

  defp persist_usage(%Run{usage: usage, run_id: run_id} = run) do
    if Usage.reports(usage) > 0 and is_binary(run_id) do
      with {:ok, heartbeat_run} <- HeartbeatEngine.get_run(run_id),
           {:ok, _} <-
             HeartbeatEngine.record_stopped_turn_usage(heartbeat_run, Usage.run_attrs(usage)) do
        :ok
      else
        error ->
          Logger.warning("native usage of a stopped run was not saved",
            component: "native_agent",
            agent_id: run.agent_id,
            issue_id: run.issue_id,
            company_id: run.company_id,
            reason: inspect(error)
          )
      end
    end
  rescue
    error ->
      Logger.warning("native usage of a stopped run was not saved",
        component: "native_agent",
        agent_id: run.agent_id,
        issue_id: run.issue_id,
        company_id: run.company_id,
        reason: Exception.message(error)
      )
  catch
    :exit, reason ->
      Logger.warning("native usage of a stopped run was not saved",
        component: "native_agent",
        agent_id: run.agent_id,
        issue_id: run.issue_id,
        company_id: run.company_id,
        reason: inspect(reason)
      )
  end

  defp drop_runner(id, pid) do
    case lookup(@runs, id) do
      %{} = entry ->
        :ets.insert(@runs, {id, %{entry | runners: MapSet.delete(entry.runners, pid)}})

      nil ->
        :ok
    end
  end

  defp update_owned(table, id, owner, fun) do
    case lookup(table, id) do
      %{owner: ^owner} = entry -> :ets.insert(table, {id, fun.(entry)})
      _ -> :ok
    end
  end

  defp lookup(table, key) do
    case :ets.lookup(table, key) do
      [{_key, value}] -> value
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp found({:ok, pid}) when is_pid(pid), do: [pid]
  defp found(_error), do: []

  defp tree_pids(sup) do
    children =
      try do
        GenServer.call(sup, :which_children, 500)
      catch
        :exit, _ -> []
      end

    Enum.flat_map(children, fn
      {Sagents.SubAgentsDynamicSupervisor, pid, _type, _modules} when is_pid(pid) ->
        helpers =
          try do
            GenServer.call(pid, :which_children, 500)
          catch
            :exit, _ -> []
          end

        [pid | for({_id, helper, _type, _mods} <- helpers, is_pid(helper), do: helper)]

      {_id, pid, _type, _modules} when is_pid(pid) ->
        [pid]

      _ ->
        []
    end)
  end

  defp await_down(ref) do
    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> :ok
    end
  end
end
