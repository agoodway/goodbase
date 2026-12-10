defmodule GoodBase.Webhooks.SweepJob do
  @moduledoc """
  Every minute, re-enqueues overdue webhook deliveries through
  `GoodBase.Webhooks.Sweep.run/0`, which holds the logic (PgFlow is not
  started in test, so tests call it directly).
  """
  use PgFlow.Job

  alias GoodBase.Webhooks.Sweep

  @job queue: :webhook_sweep, max_attempts: 1, timeout: 120, cron: "* * * * *"

  perform do
    fn _input, _ctx -> Sweep.run() end
  end
end
