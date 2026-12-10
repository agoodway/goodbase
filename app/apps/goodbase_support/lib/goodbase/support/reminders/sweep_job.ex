defmodule GoodBase.Support.Reminders.SweepJob do
  @moduledoc """
  Every minute, sweeps for unanswered human support chats via
  `GoodBase.Support.Reminders.Sweep.run/0`.
  """
  use PgFlow.Job

  alias GoodBase.Support.Reminders.Sweep

  @job queue: :support_reminder_sweep, max_attempts: 1, timeout: 120, cron: "* * * * *"

  perform do
    fn _input, _ctx ->
      {:ok, result} = Sweep.run()
      %{queued: length(result.queued), expired: result.expired}
    end
  end
end
