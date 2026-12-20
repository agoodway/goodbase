defmodule GoodBase.Notifications.SweepJob do
  @moduledoc """
  Every minute, recovers lost immediate emails and removes expired push
  registrations through `GoodBase.Notifications.Sweep.run/0`. Tests call
  it directly because PgFlow is not started in test.
  """
  use PgFlow.Job

  alias GoodBase.Notifications.Sweep

  @job queue: :notification_sweep, max_attempts: 1, timeout: 120, cron: "* * * * *"

  perform do
    fn _input, _ctx -> Sweep.run() end
  end
end
