defmodule GoodBase.AccountProfiles.Alerts.Job do
  @moduledoc "Reclaims abandoned reservations and delivers policy notices, independently of enforcement."
  use PgFlow.Job
  alias GoodBase.AccountProfiles.Alerts.Delivery
  alias GoodBase.PgFlow.Telemetry, as: JobTelemetry

  @job queue: :account_profile_alerts, max_attempts: 1, timeout: 120, cron: "* * * * *"
  perform do
    fn _input, ctx -> JobTelemetry.perform(__MODULE__, ctx, fn -> run() end) end
  end

  @doc "Run a scheduled pass at the given UTC time."
  def run(at \\ DateTime.utc_now()) do
    GoodBase.Usage.reconcile(at)
    Delivery.run(at)
  end
end
