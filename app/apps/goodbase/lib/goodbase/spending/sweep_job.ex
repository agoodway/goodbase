defmodule GoodBase.Spending.SweepJob do
  @moduledoc """
  Every minute, releases expired reservations and marks overdue sends uncertain
  through `GoodBase.Spending.Drain.run(:sweep)`.
  """
  use PgFlow.Job

  alias GoodBase.PgFlow.Telemetry, as: JobTelemetry
  alias GoodBase.Spending.Drain

  @job queue: :spending_sweep, max_attempts: 1, timeout: 120, cron: "* * * * *"

  perform do
    fn _input, ctx -> JobTelemetry.perform(__MODULE__, ctx, fn -> run() end) end
  end

  @doc "Runs one bounded drain. `opts` override the configured cap and budget."
  @spec run(keyword()) :: map()
  def run(opts \\ []), do: Drain.run(:sweep, opts)
end
