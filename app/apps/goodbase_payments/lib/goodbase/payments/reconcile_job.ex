defmodule GoodBase.Payments.ReconcileJob do
  @moduledoc """
  Nightly PgFlow cron job (04:15 UTC) that polls Stripe `GET /v2/core/events`
  over a rolling 48-hour window via `GoodBase.Payments.Reconcile.run/1`.
  """
  use PgFlow.Job

  alias GoodBase.Payments.Reconcile
  alias GoodBase.PgFlow.Telemetry, as: JobTelemetry

  @job queue: :payments_reconcile, max_attempts: 3, timeout: 600, cron: "15 4 * * *"

  perform do
    fn _input, ctx -> JobTelemetry.perform(__MODULE__, ctx, fn -> run() end) end
  end

  @doc "Runs one reconciliation pass. `opts` are forwarded to `GoodBase.Payments.Reconcile.run/1`."
  @spec run(keyword()) ::
          {:ok,
           %{processed: non_neg_integer(), skipped: non_neg_integer(), errors: non_neg_integer()}}
          | {:error, term()}
  def run(opts \\ []), do: Reconcile.run(opts)
end
