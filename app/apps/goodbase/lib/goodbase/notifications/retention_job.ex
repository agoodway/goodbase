defmodule GoodBase.Notifications.RetentionJob do
  @moduledoc """
  Daily at 03:15, deletes expired notifications and those of kinds no longer
  in the catalog, through `GoodBase.Notifications.Retention.run/0`, which
  holds the logic (PgFlow is not started in test, so tests call it directly).
  """
  use PgFlow.Job

  alias GoodBase.Notifications.Retention

  @job queue: :notification_retention, max_attempts: 1, timeout: 300, cron: "15 3 * * *"

  perform do
    fn _input, _ctx -> Retention.run() end
  end
end
