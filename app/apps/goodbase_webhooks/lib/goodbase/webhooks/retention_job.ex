defmodule GoodBase.Webhooks.RetentionJob do
  @moduledoc """
  Daily at 03:45, deletes expired webhook events through
  `GoodBase.Webhooks.Retention.run/0`, which holds the logic (PgFlow is not
  started in test, so tests call it directly).
  """
  use PgFlow.Job
  use GoodBase.PgFlow.PluginGroup

  alias GoodBase.Webhooks.{Plugin, Retention}

  @job queue: :webhook_retention, max_attempts: 1, timeout: 300, cron: "45 3 * * *"

  perform do
    Plugin.handler(&__MODULE__.execute_authorized/2, &execute(:job, &1, &2))
  end

  defp execute(:job, _input, _context), do: Retention.run()
end
