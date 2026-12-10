defmodule GoodBase.Analytics.Application do
  @moduledoc """
  Attaches `GoodBase.Analytics.Identity`'s handlers, and starts a worker for
  each of GoodAnalytics' flows when goodbase runs PgFlow.

  goodbase starts PgFlow from its own config, before this app starts, so this
  app cannot add its flows to that config. `PgFlow.start_worker/1` adds them
  at runtime instead, as `GoodBase.Routines.Supervisor` does. Without the
  workers GoodAnalytics still works: it creates partitions with plain SQL and
  plans connector deliveries in a local task.
  """

  use Application

  require Logger

  alias GoodBase.Analytics.Identity

  @flows [
    GoodAnalytics.Flows.CreatePartitions,
    GoodAnalytics.Flows.ConnectorPlanning,
    GoodAnalytics.Flows.ConnectorDelivery,
    GoodAnalytics.Flows.ConnectorReconciliation
  ]

  @impl true
  def start(_type, _args) do
    if Application.get_env(:goodbase_analytics, Identity, [])[:enabled] != false,
      do: Identity.attach()

    Supervisor.start_link(worker_children(),
      strategy: :one_for_one,
      name: GoodBase.Analytics.Supervisor
    )
  end

  # Same check as GoodBase.Application: no PgFlow config (as in test), no workers.
  defp worker_children do
    case Application.get_env(:goodbase, PgFlow) do
      opts when is_list(opts) ->
        [Supervisor.child_spec({Task, fn -> start_workers() end}, id: :flow_workers)]

      _other ->
        []
    end
  end

  defp start_workers do
    Enum.each(@flows, fn flow ->
      case PgFlow.start_worker(flow) do
        {:ok, _pid} ->
          :ok

        {:error, reason} ->
          Logger.error(
            "Analytics could not start a worker for #{inspect(flow)}: #{inspect(reason)}"
          )
      end
    end)
  end
end
