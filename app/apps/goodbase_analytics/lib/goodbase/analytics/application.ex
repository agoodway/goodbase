defmodule GoodBase.Analytics.Application do
  @moduledoc """
  Attaches `GoodBase.Analytics.Identity`'s handlers independently of worker
  selection. Only nodes selected for `goodbase_analytics` start GoodAnalytics'
  flows on the shared PgFlow executor.
  """

  use Application

  require Logger

  alias GoodBase.Analytics.{Flows, Identity}

  @behaviour GoodBase.Workloads.Source

  @impl true
  def workloads, do: [:goodbase_analytics]

  @impl true
  def start(_type, _args) do
    if Identity.enabled?(), do: Identity.attach()

    Supervisor.start_link(worker_children(),
      strategy: :one_for_one,
      name: GoodBase.Analytics.Supervisor
    )
  end

  defp worker_children do
    if GoodBase.PgFlow.consumer?(:goodbase_analytics) do
      [Supervisor.child_spec({Task, fn -> start_workers() end}, id: :flow_workers)]
    else
      []
    end
  end

  defp start_workers do
    Enum.each(Flows.configured(), fn adapter ->
      flow = adapter.source()

      case GoodBase.PgFlow.start_worker(flow, workload: :goodbase_analytics) do
        {:ok, _pid} ->
          :ok

        :disabled ->
          :ok

        {:error, reason} ->
          Logger.error(
            "Analytics could not start a worker for #{inspect(flow)}: #{inspect(reason)}"
          )
      end
    end)
  end
end
