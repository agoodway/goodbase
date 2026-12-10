defmodule GoodBase.Support.PubSub do
  @moduledoc """
  PubSub topic names and visibility-enforcing broadcast helpers for
  `apps/goodbase_support`.

  Customer topics (`support:session:<id>` and `support:ticket:<id>`) receive
  only `:public` records, so `:internal` admin notes never reach customer
  LiveViews.
  """

  alias GoodBase.Support.{Message, Session, Ticket, TicketEntry}

  @pubsub GoodBase.PubSub

  @doc "Public customer topic for a chat session."
  @spec session_topic(Ecto.UUID.t()) :: String.t()
  def session_topic(session_id), do: "support:session:#{session_id}"

  @doc "Admin topic for a single chat session (includes internal notes)."
  @spec admin_session_topic(Ecto.UUID.t()) :: String.t()
  def admin_session_topic(session_id), do: "support:admin:session:#{session_id}"

  @doc "Admin topic for the live-chat inbox list."
  @spec admin_sessions_topic() :: String.t()
  def admin_sessions_topic, do: "support:admin:sessions"

  @doc "Public customer topic for a support ticket."
  @spec ticket_topic(Ecto.UUID.t()) :: String.t()
  def ticket_topic(ticket_id), do: "support:ticket:#{ticket_id}"

  @doc "Admin topic for a single support ticket (includes internal notes)."
  @spec admin_ticket_topic(Ecto.UUID.t()) :: String.t()
  def admin_ticket_topic(ticket_id), do: "support:admin:ticket:#{ticket_id}"

  @doc "Admin topic for the tickets queue."
  @spec admin_tickets_topic() :: String.t()
  def admin_tickets_topic, do: "support:admin:tickets"

  @doc "Per-user widget control topic (for opening a chosen session from the dashboard)."
  @spec user_widget_topic(Ecto.UUID.t()) :: String.t()
  def user_widget_topic(user_id), do: "support:user:#{user_id}:widget"

  @doc "Subscribes the calling process to `topic` on `GoodBase.PubSub`."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(topic) when is_binary(topic) do
    Phoenix.PubSub.subscribe(@pubsub, topic)
  end

  @doc "Unsubscribes the calling process from `topic` on `GoodBase.PubSub`."
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(topic) when is_binary(topic) do
    Phoenix.PubSub.unsubscribe(@pubsub, topic)
  end

  @doc "Asks a signed-in user's sticky widget to open and switch to `session_id`."
  @spec broadcast_open_session(Ecto.UUID.t(), Ecto.UUID.t()) :: :ok
  def broadcast_open_session(user_id, session_id) do
    Phoenix.PubSub.broadcast(@pubsub, user_widget_topic(user_id), {:open_session, session_id})
    :ok
  end

  @doc """
  Broadcasts a persisted `Message`. `:public` messages go to both the customer
  and admin session topics; `:internal` messages go only to the admin topic.
  """
  @spec broadcast_message(Message.t()) :: :ok
  def broadcast_message(%Message{session_id: session_id, visibility: :public} = message) do
    Phoenix.PubSub.broadcast(@pubsub, session_topic(session_id), {:message_created, message})

    Phoenix.PubSub.broadcast(
      @pubsub,
      admin_session_topic(session_id),
      {:message_created, message}
    )

    :ok
  end

  def broadcast_message(%Message{session_id: session_id, visibility: :internal} = message) do
    Phoenix.PubSub.broadcast(
      @pubsub,
      admin_session_topic(session_id),
      {:message_created, message}
    )

    :ok
  end

  @doc "Broadcasts a session state change to customer and admin topics."
  @spec broadcast_session(Session.t()) :: :ok
  def broadcast_session(%Session{id: session_id} = session) do
    Phoenix.PubSub.broadcast(@pubsub, session_topic(session_id), {:session_updated, session})

    Phoenix.PubSub.broadcast(
      @pubsub,
      admin_session_topic(session_id),
      {:session_updated, session}
    )

    Phoenix.PubSub.broadcast(@pubsub, admin_sessions_topic(), {:session_updated, session})
    :ok
  end

  @doc """
  Broadcasts a transient bot streaming event (`{:bot_stream_start, id}`,
  `{:bot_stream_chunk, id, delta}`, `{:bot_stream_end, id}`) to customer and
  admin views watching the session.
  """
  @spec broadcast_bot_stream(Ecto.UUID.t(), tuple()) :: :ok
  def broadcast_bot_stream(session_id, event) when is_tuple(event) do
    Phoenix.PubSub.broadcast(@pubsub, session_topic(session_id), event)
    Phoenix.PubSub.broadcast(@pubsub, admin_session_topic(session_id), event)
    :ok
  end

  @doc """
  Broadcasts a persisted `TicketEntry`. `:public` entries go to both customer
  and admin ticket topics; `:internal` entries go only to the admin topic.
  """
  @spec broadcast_ticket_entry(TicketEntry.t()) :: :ok
  def broadcast_ticket_entry(%TicketEntry{ticket_id: ticket_id, visibility: :public} = entry) do
    Phoenix.PubSub.broadcast(@pubsub, ticket_topic(ticket_id), {:ticket_entry_created, entry})

    Phoenix.PubSub.broadcast(
      @pubsub,
      admin_ticket_topic(ticket_id),
      {:ticket_entry_created, entry}
    )

    :ok
  end

  def broadcast_ticket_entry(%TicketEntry{ticket_id: ticket_id, visibility: :internal} = entry) do
    Phoenix.PubSub.broadcast(
      @pubsub,
      admin_ticket_topic(ticket_id),
      {:ticket_entry_created, entry}
    )

    :ok
  end

  @doc "Broadcasts a ticket change to customer and admin topics."
  @spec broadcast_ticket(Ticket.t()) :: :ok
  def broadcast_ticket(%Ticket{id: ticket_id} = ticket) do
    Phoenix.PubSub.broadcast(@pubsub, ticket_topic(ticket_id), {:ticket_updated, ticket})
    Phoenix.PubSub.broadcast(@pubsub, admin_ticket_topic(ticket_id), {:ticket_updated, ticket})
    Phoenix.PubSub.broadcast(@pubsub, admin_tickets_topic(), {:ticket_updated, ticket})
    :ok
  end
end
