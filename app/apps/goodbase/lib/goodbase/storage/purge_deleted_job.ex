defmodule GoodBase.Storage.PurgeDeletedJob do
  @moduledoc """
  Daily PgFlow job (03:30 UTC) that delegates to
  `GoodBase.Storage.PurgeDeleted.run/0` to remove soft-deleted cloud objects
  and database rows after the retention window.
  """
  use PgFlow.Job

  alias GoodBase.Storage.PurgeDeleted

  @job queue: :storage_purge_deleted, max_attempts: 1, timeout: 300, cron: "30 3 * * *"

  perform do
    fn _input, _ctx -> PurgeDeleted.run() end
  end
end
