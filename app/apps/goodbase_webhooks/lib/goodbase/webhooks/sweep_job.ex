defmodule GoodBase.Webhooks.SweepJob do
  @moduledoc """
  Every minute, re-enqueues overdue webhook deliveries through
  `GoodBase.Webhooks.Sweep.run/0`, which holds the logic (PgFlow is not
  started in test, so tests call it directly).
  """
  use PgFlow.Job
  use GoodBase.PgFlow.PluginGroup

  alias GoodBase.Webhooks.{Plugin, Sweep}

  @job queue: :webhook_sweep, max_attempts: 1, timeout: 120, cron: "* * * * *"

  perform do
    Plugin.handler(&__MODULE__.execute_authorized/2, &execute(:job, &1, &2))
  end

  defp execute(:job, _input, _context), do: Sweep.run()
end
