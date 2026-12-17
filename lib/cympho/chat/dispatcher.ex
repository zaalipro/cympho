defmodule Cympho.Chat.Dispatcher do
  @moduledoc """
  Runs private-chat turns: at most one worker per `{company_id, agent_id}`,
  each draining that agent's pending messages with `Cympho.Chat.Turn.drain/3`.

  It is kicked by `{:chat_kick, company_id, agent_id}` on the internal
  `"chat:dispatch"` topic (published by `Cympho.Chat.send_message/4`) and
  retries held messages every 15 s. At boot it fails every `reading` message
  as `interrupted`, since no worker survived the restart, and each tick fails
  `reading` messages older than any live turn (left by a worker whose rows
  could not be failed). Workers are linked to the dispatcher, so a dispatcher
  crash takes them (and their adapter sessions) with it. While agent runs are
  off it never starts a worker, and its boot holds every pending message as
  `waiting`/`runs_off`.
  """

  use GenServer
  require Logger

  alias Cympho.Chat
  alias Cympho.Chat.Turn

  @tick_ms 15_000
  # Longer than any live turn (Turn's 180 s timeout plus its 10 s cancel wait).
  @reading_max_s 300

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Starts a worker for the agent when none runs; `:ok` even when the dispatcher is down."
  def kick(company_id, agent_id) do
    if GenServer.whereis(__MODULE__),
      do: GenServer.cast(__MODULE__, {:kick, company_id, agent_id})

    :ok
  end

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    :ok = Phoenix.PubSub.subscribe(Cympho.PubSub, "chat:dispatch")
    # The boot sweep runs in handle_continue so a slow database never blocks
    # the supervisor (and the Endpoint after it).
    {:ok, %{workers: %{}}, {:continue, :boot}}
  end

  @impl true
  def handle_continue(:boot, state) do
    boot_sweep()
    send(self(), :tick)
    {:noreply, state}
  end

  # A database error here must not crash-loop the dispatcher (and the app's
  # supervisor with it); the tick still fails stranded `reading` rows.
  defp boot_sweep do
    Chat.fail_stale_reading()
    # Rows held under an earlier boot (agent busy, slots full, ...) would keep
    # that reason while this one never runs a turn.
    unless Chat.runs_enabled?(), do: Chat.hold_all_pending("runs_off")
  rescue
    error ->
      Logger.error("chat boot sweep failed",
        component: "chat_dispatcher",
        reason: Exception.message(error)
      )
  end

  @impl true
  def handle_cast({:kick, company_id, agent_id}, state),
    do: {:noreply, maybe_start(state, company_id, agent_id)}

  @impl true
  def handle_info({:chat_kick, company_id, agent_id}, state),
    do: {:noreply, maybe_start(state, company_id, agent_id)}

  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick_ms)
    fail_stranded()

    state =
      if Chat.runs_enabled?() do
        Enum.reduce(pending_agents(), state, fn {company_id, agent_id}, acc ->
          start_worker(acc, company_id, agent_id)
        end)
      else
        state
      end

    {:noreply, state}
  end

  # A worker finished: its reply arrives first, then the monitor is flushed.
  def handle_info({ref, _result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | workers: Map.delete(state.workers, ref)}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.workers, ref) do
      {nil, _workers} ->
        {:noreply, state}

      {{company_id, agent_id}, workers} ->
        if reason != :normal do
          Logger.warning("chat worker stopped",
            component: "chat_dispatcher",
            company_id: company_id,
            agent_id: agent_id
          )

          fail_interrupted(company_id, agent_id)
        end

        {:noreply, %{state | workers: workers}}
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  # A failed query (say a short database outage) must not crash the
  # dispatcher: that would take every linked worker, in every company, with it.
  defp pending_agents do
    Chat.pending_agents()
  rescue
    error ->
      Logger.error("chat tick failed",
        component: "chat_dispatcher",
        reason: Exception.message(error)
      )

      []
  end

  # Rows left `reading` when fail_interrupted/2 failed: no live turn is older.
  defp fail_stranded do
    Chat.fail_stale_reading(@reading_max_s)
  rescue
    error ->
      Logger.error("chat stranded rows not failed",
        component: "chat_dispatcher",
        reason: Exception.message(error)
      )
  end

  # Rows left `reading` here are failed by a later tick (fail_stranded/0).
  defp fail_interrupted(company_id, agent_id) do
    Chat.fail_reading(company_id, agent_id, "interrupted")
  rescue
    error ->
      Logger.error("chat worker rows not failed",
        component: "chat_dispatcher",
        company_id: company_id,
        agent_id: agent_id,
        reason: Exception.message(error)
      )
  end

  defp maybe_start(state, company_id, agent_id) do
    if Chat.runs_enabled?(), do: start_worker(state, company_id, agent_id), else: state
  end

  defp start_worker(state, company_id, agent_id) do
    if {company_id, agent_id} in Map.values(state.workers) do
      state
    else
      task =
        Task.Supervisor.async(Cympho.TaskSupervisor, fn ->
          Turn.drain(company_id, agent_id, [])
        end)

      put_in(state.workers[task.ref], {company_id, agent_id})
    end
  end
end
