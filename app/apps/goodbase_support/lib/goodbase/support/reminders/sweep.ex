defmodule GoodBase.Support.Reminders.Sweep do
  @moduledoc """
  Enqueues unanswered-chat reminder rows idempotently and expires stuck
  `:sending` claims to `:uncertain` (never auto-resending to avoid duplicates).
  """
  import Ecto.Query

  alias GoodBase.Repo
  alias GoodBase.Support.Reminders.Pending
  alias GoodBase.Support.UnansweredReminder

  @stuck_sending_minutes 10

  @doc """
  Finds due unanswered sessions, inserts `:queued` reminder rows idempotently,
  and marks stuck `:sending` claims as `:uncertain`.
  """
  @spec run(DateTime.t()) ::
          {:ok, %{queued: [UnansweredReminder.t()], expired: non_neg_integer()}}
  def run(now \\ DateTime.utc_now()) do
    expired = expire_stuck_claims(now)

    queued =
      case Application.get_env(:goodbase_support, :admin_alert_email) do
        email when is_binary(email) and email != "" ->
          minutes = Application.get_env(:goodbase_support, :unanswered_reminder_minutes, 10)

          now
          |> Pending.due_sessions(minutes)
          |> Enum.flat_map(&enqueue_row(&1, email))

        _ ->
          []
      end

    {:ok, %{queued: queued, expired: expired}}
  end

  defp enqueue_row(%{session_id: session_id, anchor_message_id: anchor_id}, email) do
    changeset =
      UnansweredReminder.create_changeset(%UnansweredReminder{}, %{
        session_id: session_id,
        anchor_message_id: anchor_id,
        recipient_email: email,
        state: :queued
      })

    case Repo.insert(changeset, on_conflict: :nothing, returning: true) do
      {:ok, %UnansweredReminder{id: id} = reminder} when not is_nil(id) ->
        maybe_enqueue_delivery_job(id)
        [reminder]

      _ ->
        []
    end
  end

  defp expire_stuck_claims(now) do
    cutoff = DateTime.add(now, -@stuck_sending_minutes * 60, :second)

    {count, _} =
      Repo.update_all(
        from(r in UnansweredReminder,
          where: r.state == :sending and r.claimed_at <= ^cutoff
        ),
        set: [state: :uncertain, updated_at: now]
      )

    count
  end

  defp maybe_enqueue_delivery_job(reminder_id) do
    if is_list(Application.get_env(:goodbase, PgFlow)) do
      _ = PgFlow.enqueue(GoodBase.Support.Reminders.DeliverJob, %{"reminder_id" => reminder_id})
    end

    :ok
  end
end
