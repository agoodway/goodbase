defmodule GoodBase.Notifications.DigestJob do
  @moduledoc """
  Every minute, enqueues a `GoodBase.Notifications.SendDigestJob` for each
  due digest schedule and advances it, through
  `GoodBase.Notifications.Digest.dispatch/1`, which holds the logic (PgFlow
  is not started in test, so tests call it directly).
  """
  use PgFlow.Job

  alias GoodBase.Notifications.Digest

  @job queue: :notification_digest_dispatch, max_attempts: 1, timeout: 120, cron: "* * * * *"

  perform do
    fn _input, _ctx -> Digest.dispatch() end
  end
end
