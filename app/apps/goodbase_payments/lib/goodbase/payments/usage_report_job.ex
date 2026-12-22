defmodule GoodBase.Payments.UsageReportJob do
  @moduledoc """
  Hourly PgFlow cron job that flushes committed `GoodBase.Usage` deltas for all
  metered subscriptions to Stripe Billing Meters via
  `GoodBase.Payments.UsageReporter.flush_all/1`.
  """
  use PgFlow.Job

  alias GoodBase.Payments.UsageReporter
  alias GoodBase.PgFlow.Telemetry, as: JobTelemetry

  @job queue: :payments_usage_report, max_attempts: 3, timeout: 600, cron: "0 * * * *"

  perform do
    fn _input, ctx -> JobTelemetry.perform(__MODULE__, ctx, fn -> run() end) end
  end

  @doc "Runs one metered usage flush pass across all active metered subscriptions."
  @spec run(keyword()) ::
          {:ok,
           %{
             accounts: non_neg_integer(),
             reported: non_neg_integer(),
             skipped: non_neg_integer(),
             errors: non_neg_integer()
           }}
  def run(opts \\ []), do: UsageReporter.flush_all(opts)
end
