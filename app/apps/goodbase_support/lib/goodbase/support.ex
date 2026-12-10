defmodule GoodBase.Support do
  @moduledoc """
  Public context facade for `apps/goodbase_support`: live chat sessions,
  support tickets, optional bot responders, and unanswered-chat reminders.

  See `docs/superpowers/specs/2026-12-10-support-app-design.md` and the
  "Support" section of `app/README.md`.
  """

  alias GoodBase.Support.{Sessions, Tickets}

  ## Sessions

  defdelegate get_or_create_session(caller, opts \\ []), to: Sessions
  defdelegate start_new_session(caller, opts \\ []), to: Sessions
  defdelegate get_active_session(caller), to: Sessions
  defdelegate get_customer_session(caller, session_id), to: Sessions
  defdelegate list_customer_sessions(caller, opts \\ []), to: Sessions
  defdelegate list_public_messages(session_id), to: Sessions
  defdelegate send_customer_message(caller, session_id, attrs), to: Sessions
  defdelegate capture_visitor_email(caller, session_id, attrs), to: Sessions

  defdelegate list_admin_sessions(scope, opts \\ []), to: Sessions
  defdelegate get_admin_session(scope, session_id), to: Sessions
  defdelegate list_admin_messages(scope, session_id), to: Sessions
  defdelegate send_admin_message(scope, session_id, attrs, opts \\ []), to: Sessions
  defdelegate take_over_session(scope, session_id), to: Sessions
  defdelegate hand_back_to_bot(scope, session_id), to: Sessions
  defdelegate close_session(scope, session_id), to: Sessions
  defdelegate reopen_session(scope, session_id), to: Sessions

  ## Tickets

  defdelegate create_ticket_from_admin(scope, attrs), to: Tickets
  defdelegate create_ticket_from_dashboard(scope, attrs), to: Tickets
  defdelegate create_ticket_from_chat(actor, session_id, attrs), to: Tickets
  defdelegate list_customer_tickets(scope, opts \\ []), to: Tickets
  defdelegate get_customer_ticket(scope, ticket_id), to: Tickets
  defdelegate list_session_tickets(session_id), to: Tickets
  defdelegate list_public_ticket_entries(ticket_id), to: Tickets
  defdelegate reply_to_ticket_as_customer(scope, ticket_id, attrs), to: Tickets

  defdelegate list_admin_tickets(scope, opts \\ []), to: Tickets
  defdelegate get_admin_ticket(scope, ticket_id), to: Tickets
  defdelegate list_admin_ticket_entries(scope, ticket_id), to: Tickets
  defdelegate reply_to_ticket_as_admin(scope, ticket_id, attrs, opts \\ []), to: Tickets
  defdelegate update_ticket(scope, ticket_id, attrs), to: Tickets
  defdelegate admin_stats(scope), to: Tickets
end
