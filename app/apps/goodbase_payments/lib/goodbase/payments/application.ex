defmodule GoodBase.Payments.Application do
  @moduledoc false

  use Application
  @behaviour GoodBase.Workloads.Source

  alias GoodBase.Payments.{Catalog, Supervisor, Telemetry}

  @workload {:goodbase_payments, :workers}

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
    GoodBase.DebugLog.register(capture: Telemetry.debug_log_events())
    GoodBaseWeb.Telemetry.register_metrics(Telemetry)
    :ok
  end
end
