defmodule GoodBase.Workloads.Membership do
  @moduledoc """
  Emits `[:goodbase, :workloads, :join | :leave]` once per provider change
  observed here. `source_node` identifies the provider, not the observer.
  A leave means visibility ended, whether by withdrawal, exit or partition.
  The initial snapshot is not a sequence of new joins.
  """

  use GenServer

  alias GoodBase.Workloads.Discovery

  @doc "Starts observing the local discovery scope."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(_opts) do
    {ref, _snapshot} = Discovery.subscribe()
    {:ok, ref}
  end

  @impl true
  def handle_info({ref, action, key, providers}, ref) when action in [:join, :leave] do
    for pid <- providers do
      :telemetry.execute([:goodbase, :workloads, action], %{count: 1}, %{
        workload: key,
        source_node: node(pid),
        provider: pid
      })
    end

    {:noreply, ref}
  end
end
