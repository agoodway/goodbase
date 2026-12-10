defmodule GoodBase.Support.Reminders.Deliver do
  @moduledoc """
  Fenced delivery worker for a single `GoodBase.Support.UnansweredReminder`.

  Claims a `:queued` reminder atomically with a `claim_token`, re-checks
  whether the chat is still unanswered right before sending, and transitions
  only under the matching `claim_token` to `:sent`, `:cancelled`, or `:failed`.
  """
  import Ecto.Query

  alias GoodBase.Repo
  alias GoodBase.Support.{Emails, Session, UnansweredReminder}
  alias GoodBase.Support.Reminders.Pending

  @doc "Claims and processes `reminder_id`, returning `:sent | :cancelled | :skipped | {:error, term()}`."
  @spec run(Ecto.UUID.t()) :: :sent | :cancelled | :skipped | {:error, term()}
  def run(reminder_id) do
    claim_token = Ecto.UUID.generate()
    now = DateTime.utc_now()

    {claimed, _} =
      Repo.update_all(
        from(r in UnansweredReminder,
          where: r.id == ^reminder_id and r.state == :queued
        ),
        set: [
          state: :sending,
          claim_token: claim_token,
          claimed_at: now,
          attempt_count: 1,
          updated_at: now
        ]
      )

    if claimed == 1 do
      process_claimed(reminder_id, claim_token)
    else
      :skipped
    end
  end

  defp process_claimed(reminder_id, claim_token) do
    reminder = Repo.get!(UnansweredReminder, reminder_id)

    if Pending.still_unanswered?(reminder.session_id, reminder.anchor_message_id) do
      deliver_email(reminder, claim_token)
    else
      finish(reminder.id, claim_token, state: :cancelled)
      :cancelled
    end
  end

  defp deliver_email(reminder, claim_token) do
    session = Repo.get!(Session, reminder.session_id)
    who = session.visitor_email || session.visitor_name || session.short_code

    case Emails.send_admin_alert(
           "Unanswered chat (#{session.short_code})",
           "#{who} is still waiting for a support reply.",
           Emails.admin_url("/admin/support/chats/#{session.id}")
         ) do
      :ok ->
        finish(reminder.id, claim_token, state: :sent, sent_at: DateTime.utc_now())
        :sent

      {:error, reason} ->
        finish(reminder.id, claim_token, state: :failed, last_error: inspect(reason))
        {:error, reason}
    end
  end

  defp finish(reminder_id, claim_token, fields) do
    now = DateTime.utc_now()

    Repo.update_all(
      from(r in UnansweredReminder,
        where: r.id == ^reminder_id and r.claim_token == ^claim_token
      ),
      set: Keyword.put(fields, :updated_at, now)
    )
  end
end
