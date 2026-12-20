defmodule GoodBase.Support.Reminders.Pending do
  @moduledoc """
  Finds open human-mode chat sessions whose earliest unanswered customer
  message is older than the configured reminder threshold, using a `JOIN
  LATERAL` query modeled on GoodSupport's unanswered-chat sweep.
  """

  alias GoodBase.Repo

  @doc """
  Returns maps `%{session_id: uuid, anchor_message_id: uuid, short_code: String.t()}`
  for open `:human` sessions waiting longer than `threshold_minutes` without a
  reminder row for their current unanswered stretch.
  """
  @spec due_sessions(DateTime.t(), pos_integer(), pos_integer()) :: [map()]
  def due_sessions(now \\ DateTime.utc_now(), threshold_minutes \\ 10, limit \\ 100) do
    cutoff = DateTime.add(now, -threshold_minutes * 60, :second)

    %{rows: rows} =
      Repo.query!(
        """
        SELECT s.id, anchor.id, s.short_code
        FROM support_sessions s
        JOIN LATERAL (
          SELECT m.id, m.inserted_at
          FROM support_messages m
          WHERE m.session_id = s.id
            AND m.sender_type = 'customer'
            AND m.visibility = 'public'
            AND (s.last_support_message_at IS NULL OR m.inserted_at > s.last_support_message_at)
          ORDER BY m.inserted_at ASC
          LIMIT 1
        ) anchor ON TRUE
        LEFT JOIN support_unanswered_reminders r
          ON r.session_id = s.id AND r.anchor_message_id = anchor.id
        WHERE s.status = 'waiting_on_support'
          AND s.responder_mode = 'human'
          AND anchor.inserted_at <= $1
          AND r.id IS NULL
        ORDER BY anchor.inserted_at ASC
        LIMIT $2
        """,
        [cutoff, limit]
      )

    Enum.map(rows, fn [session_id, anchor_id, short_code] ->
      %{
        session_id: Ecto.UUID.cast!(session_id),
        anchor_message_id: Ecto.UUID.cast!(anchor_id),
        short_code: short_code
      }
    end)
  end

  @doc "True if the session is still open in `:human` mode and unanswered since `anchor_message_id`."
  @spec still_unanswered?(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def still_unanswered?(session_id, anchor_message_id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT 1
        FROM support_sessions s
        JOIN support_messages m ON m.id = $2 AND m.session_id = s.id
        WHERE s.id = $1
          AND s.status = 'waiting_on_support'
          AND s.responder_mode = 'human'
          AND (s.last_support_message_at IS NULL OR m.inserted_at > s.last_support_message_at)
        LIMIT 1
        """,
        [Ecto.UUID.dump!(session_id), Ecto.UUID.dump!(anchor_message_id)]
      )

    rows != []
  end
end
