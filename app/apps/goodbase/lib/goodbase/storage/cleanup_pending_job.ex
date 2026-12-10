defmodule GoodBase.Storage.CleanupPendingJob do
  @moduledoc """
  Hourly PgFlow job that delegates to `GoodBase.Storage.CleanupPending.run/0`
  to sweep expired unconfirmed direct uploads.
  """
  use PgFlow.Job

  alias GoodBase.Storage.CleanupPending

  @job queue: :storage_cleanup_pending, max_attempts: 1, timeout: 300, cron: "20 * * * *"

  perform do
    fn _input, _ctx -> CleanupPending.run() end
  end
end
