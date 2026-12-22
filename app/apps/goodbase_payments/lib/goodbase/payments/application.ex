defmodule GoodBase.Payments.Application do
  @moduledoc false

  use Application
  @behaviour GoodBase.Workloads.Source

  alias GoodBase.Payments.{Catalog, Supervisor}

  @workload {:goodbase_payments, :workers}

  @telemetry_events [
    [:goodbase_payments, :stripe, :request, :stop],
    [:goodbase_payments, :stripe, :request, :exception],
    [:goodbase_payments, :event, :stop]
  ]

  @impl true
  def workloads, do: [@workload]

  @impl true
  def start(_type, _args) do
    prepare!()
    Supervisor.start_link([])
  end

  @doc "Validates payments configuration and registers telemetry capture with DebugLog."
  @spec prepare!() :: :ok
  def prepare! do
    Catalog.validate!()
    GoodBase.DebugLog.register(capture: @telemetry_events)
    :ok
  end
end
