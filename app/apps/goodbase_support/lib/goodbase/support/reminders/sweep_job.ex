defmodule GoodBase.Support.Reminders.SweepJob do
  @moduledoc """
  Every minute, sweeps for unanswered human support chats via
  `GoodBase.Support.Reminders.Sweep.run/0`.
  """
  use PgFlow.Job
  use GoodBase.PgFlow.PluginGroup

  alias GoodBase.Support.Plugin
  alias GoodBase.Support.Reminders.Sweep

  @job queue: :support_reminder_sweep,
       max_attempts: 1,
       base_delay: 30,
       timeout: 120,
       cron: "* * * * *"

  perform do
    Plugin.handler(&__MODULE__.execute_authorized/2, &execute(:job, &1, &2))
  end

  defp execute(:job, _input, _ctx) do
    {:ok, result} = Sweep.run()
    %{queued: length(result.queued), expired: result.expired}
  end
end
