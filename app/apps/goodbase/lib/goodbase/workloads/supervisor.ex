defmodule GoodBase.Workloads.Supervisor do
  @moduledoc "Restarts the membership observer when the scope loses its subscriptions."

  use Supervisor

  alias GoodBase.Workloads.{Discovery, Membership}

  @doc "Starts discovery before the membership observer."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: Supervisor.init([Discovery, Membership], strategy: :rest_for_one)
end
