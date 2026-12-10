defmodule GoodBase.Support.Reminders.DeliverJob do
  @moduledoc """
  Delivers one fenced unanswered-chat reminder via
  `GoodBase.Support.Reminders.Deliver.run/1`.
  """
  use PgFlow.Job

  alias GoodBase.Support.Reminders.Deliver

  @job queue: :support_reminder_deliver, max_attempts: 3, timeout: 60

  perform do
    fn %{"reminder_id" => reminder_id}, _ctx ->
      case Deliver.run(reminder_id) do
        {:error, reason} -> raise "support reminder delivery failed: #{inspect(reason)}"
        status -> %{status: Atom.to_string(status)}
      end
    end
  end
end
