defmodule GoodBase.Webhooks.RetentionJob do
  @moduledoc """
  Daily at 03:45, deletes expired webhook events through
  `GoodBase.Webhooks.Retention.run/0`, which holds the logic (PgFlow is not
  started in test, so tests call it directly).
  """
  use PgFlow.Job

  alias GoodBase.Webhooks.Retention

  @job queue: :webhook_retention, max_attempts: 1, timeout: 300, cron: "45 3 * * *"

  perform do
    fn _input, _ctx -> Retention.run() end
  end
end
