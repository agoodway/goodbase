defmodule GoodBase.Horde.Supervisor do
  @moduledoc """
  Supervises the Horde cluster subtree in startup order: registry, dynamic
  supervisor, then cluster monitor.

  Uses `:rest_for_one` so a registry restart also restarts the dynamic
  supervisor (re-registering its children) while a cluster monitor crash leaves
  running distributed processes untouched.
  """

  use Supervisor

  alias GoodBase.Horde.ClusterMonitor
  alias GoodBase.Horde.DynamicSupervisor, as: HordeDynamicSupervisor
  alias GoodBase.Horde.Registry, as: HordeRegistry

  @doc "Starts the Horde supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      HordeRegistry,
      HordeDynamicSupervisor,
      ClusterMonitor
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
