defmodule GoodBase.Plugins.Supervisor do
  @moduledoc "Node-local activation runtime. PostgreSQL arbitrates cluster worker ownership."
  use Supervisor
  alias GoodBase.{Hooks, Plugins}
  alias GoodBase.Hooks.{DeliveryAdapter, Live}

  defmodule Accounts do
    @moduledoc "Keep registered account children across reconciler restarts."
    use Supervisor

    @doc "Starts after the shared owners and stops before them."
    def start_link(_), do: Supervisor.start_link(__MODULE__, [])

    @impl true
    def init(_) do
      Supervisor.init(
        [{DynamicSupervisor, strategy: :one_for_one, name: Plugins.Children}, Plugins.Reconciler],
        strategy: :rest_for_one
      )
    end
  end

  @doc "Starts the node-local tree."
  def start_link(mode), do: Supervisor.start_link(__MODULE__, mode, name: __MODULE__)
  @doc "Append to Core after PgFlow and before the data migration dispatcher."
  def runtime_children,
    do: [
      {Plugins.Runtime, name: Plugins.Runtime, placement: :core},
      __MODULE__.Accounts
    ]

  @doc "Append to the Web tree after Endpoint so signaling outlives draining owners."
  def web_child, do: {Plugins.Runtime, name: Plugins.Runtime.Web, placement: :web}

  @impl true
  def init(mode) do
    runtime = Hooks.runtime()

    live =
      case runtime.delivery do
        {DeliveryAdapter, _} -> Live.children()
        _ -> []
      end

    late = if mode == :infrastructure, do: [], else: runtime_children()

    Supervisor.init(
      live ++
        [
          Plugins.Cache,
          {Registry, keys: :unique, name: Plugins.Registry}
        ] ++ late,
      strategy: :rest_for_one
    )
  end
end
