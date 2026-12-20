defmodule GoodBase.Support.Reminders.DeliverJob do
  @moduledoc """
  Delivers one fenced unanswered-chat reminder via
  `GoodBase.Support.Reminders.Deliver.run/1`.
  """
  use PgFlow.Job
  use GoodBase.PgFlow.PluginGroup

  alias GoodBase.Support.Plugin
  alias GoodBase.Support.Reminders.Deliver

  @job queue: :support_reminder_deliver, max_attempts: 3, base_delay: 30, timeout: 60

  perform do
    Plugin.handler(&__MODULE__.execute_authorized/2, &execute(:job, &1, &2))
  end

  defp execute(:job, %{"reminder_id" => reminder_id}, _ctx) do
    case Deliver.run(reminder_id) do
      {:error, reason} -> raise "support reminder delivery failed: #{inspect(reason)}"
      status -> %{status: Atom.to_string(status)}
    end
  end
end
