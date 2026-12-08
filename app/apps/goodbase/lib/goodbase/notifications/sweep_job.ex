defmodule GoodBase.Notifications.SweepJob do
  @moduledoc """
  Every minute, recovers immediate notification emails whose job was lost,
  through `GoodBase.Notifications.Sweep.run/0`, which holds the logic (PgFlow
  is not started in test, so tests call it directly).
  """
  use PgFlow.Job

  alias GoodBase.Notifications.Sweep

  @job queue: :notification_sweep, max_attempts: 1, timeout: 120, cron: "* * * * *"

  perform do
    fn _input, _ctx -> Sweep.run() end
  end
end
