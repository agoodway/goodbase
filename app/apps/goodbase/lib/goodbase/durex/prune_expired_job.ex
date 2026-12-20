defmodule GoodBase.Durex.PruneExpiredJob do
  @moduledoc """
  Hourly PgFlow job that delegates to `GoodBase.Durex.PruneExpired.run/0`
  to reclaim expired PostgreSQL checkpoint rows.
  """
  use PgFlow.Job

  alias GoodBase.Durex.PruneExpired

  @job queue: :durex_prune_expired, max_attempts: 1, timeout: 300, cron: "15 * * * *"

  perform do
    fn _input, _ctx -> PruneExpired.run() end
  end
end
