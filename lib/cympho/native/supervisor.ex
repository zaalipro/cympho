defmodule Cympho.Native.Supervisor do
  @moduledoc """
  Holds the Broker and the DynamicSupervisor of Native AgentSupervisor trees.
  `:one_for_all`, so losing either one stops every Native tree and both restart
  empty. The Broker starts first so its ETS tables exist before any tree.
  """

  use Supervisor

  def start_link(arg), do: Supervisor.start_link(__MODULE__, arg, name: __MODULE__)

  @impl true
  def init(_arg) do
    Supervisor.init(
      [
        Cympho.Native.Broker,
        {DynamicSupervisor, name: Cympho.Native.AgentSupervisors, strategy: :one_for_one}
      ],
      strategy: :one_for_all
    )
  end
end
