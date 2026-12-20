defmodule GoodBase.Spending.ReconcileJob do
  @moduledoc """
  Every minute, looks up due uncertain calls with their operation adapter
  through `GoodBase.Spending.Drain.run(:reconcile)`.
  """
  use PgFlow.Job

  alias GoodBase.PgFlow.Telemetry, as: JobTelemetry
  alias GoodBase.Spending.Drain

  @job queue: :spending_reconcile, max_attempts: 1, timeout: 120, cron: "* * * * *"

  perform do
    fn _input, ctx -> JobTelemetry.perform(__MODULE__, ctx, fn -> run() end) end
  end

  @doc "Runs one bounded drain. `opts` override the configured cap and budget."
  @spec run(keyword()) :: map()
  def run(opts \\ []), do: Drain.run(:reconcile, opts)
end
