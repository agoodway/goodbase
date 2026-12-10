defmodule GoodBase.PgRest.Metrics do
  @moduledoc """
  `Telemetry.Metrics` definitions for PgRest requests and SQL queries, registered
  with `GoodBaseWeb.Telemetry.register_metrics/1` when `:goodbase_pgrest` is
  enabled.
  """

  import Telemetry.Metrics

  @doc "Returns the `Telemetry.Metrics` definitions for PgRest."
  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    [
      summary("pgrest.request.stop.duration",
        tags: [:method, :resource, :status],
        unit: {:native, :millisecond}
      ),
      counter("pgrest.request.stop.count",
        tags: [:method, :resource, :status, :error_code]
      ),
      summary("pgrest.query.stop.duration",
        tags: [:prepared],
        unit: {:native, :millisecond}
      ),
      counter("pgrest.query.stop.count",
        tags: [:error_kind],
        keep: &(&1[:error_kind] != nil)
      ),
      counter("pgrest.query.exception.count",
        tags: [:kind]
      )
    ]
  end
end
