defmodule GoodBase.SupportWeb.WidgetLive do
  @moduledoc """
  Sticky floating support chat widget mounted across public and dashboard pages
  via `config :goodbase_web, :root_body`.

  Supports anonymous visitors (via the signed `_goodbase_support_visitor`
  cookie copied to the Phoenix session) and signed-in users, live PubSub
  messages, live streaming bot responses, inline email capture, and creating
  linked support tickets directly from the chat.
  """
  use GoodBase.SupportWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.Authorization
  alias GoodBase.Repo
  alias GoodBase.Support
  alias GoodBase.Support.{Message, PubSub, Session, Ticket, VisitorToken}

  @impl true
  def mount(_params, session, socket) do
    {caller, scope, account} = resolve_caller(session)

    if match?(%Scope{}, scope) and Scope.impersonating?(scope) do
      {:ok, assign(socket, hidden?: true), layout: false}
    else
      active = Support.get_active_session(caller)

      socket =
        socket
        |> assign(
          hidden?: false,
          open?: false,
          unread?: false,
          caller: caller,
          current_scope: scope,
          current_account: account,
          start_path: session["start_path"],
          ga_cookies: session["ga_cookies"] || %{},
          session: active,
          sessions: [],
          tickets: if(active, do: Support.list_session_tickets(active.id), else: []),
          messages_empty?: true,
          bot_stream_id: nil,
          bot_stream_text: nil,
          show_sessions?: false,
          show_email_form?: false,
          show_ticket_form?: false,
          error_notice: nil,
          message_form: to_form(%{"body" => ""}, as: :message),
          message_seq: 0,
          email_form: to_form(%{"email" => "", "name" => ""}, as: :visitor),
          ticket_form:
            to_form(%{"subject" => "", "description" => "", "email" => ""}, as: :ticket)
        )
        |> stream_configure(:messages, dom_id: &"widget-msg-#{&1.id}")
        |> load_messages(active)

      if connected?(socket), do: subscribe_on_mount(active, scope)

      {:ok, socket, layout: false}
    end
  end

  @impl true
  def handle_event("toggle_widget", _params, socket) do
    open? = not socket.assigns.open?

    socket =
      socket
      |> assign(open?: open?, unread?: if(open?, do: false, else: socket.assigns.unread?))
      |> then(fn s -> if open?, do: load_messages(s, s.assigns.session), else: s end)

    {:noreply, socket}
  end

  def handle_event("close_widget", _params, socket) do
    {:noreply, assign(socket, open?: false)}
  end

  def handle_event("send_message", %{"message" => %{"body" => body}}, socket) do
    trimmed = String.trim(body || "")

    if trimmed == "" do
      {:noreply, socket}
    else
      with {:ok, session, socket} <- ensure_session(socket),
           {:ok, _msg, updated_session} <-
             Support.send_customer_message(socket.assigns.caller, session.id, %{body: trimmed}) do
        show_email? =
          is_nil(updated_session.user_id) and is_nil(updated_session.visitor_email)

        {:noreply,
         socket
         |> assign(
           session: updated_session,
           error_notice: nil,
           show_email_form?: show_email? or socket.assigns.show_email_form?,
           message_form: to_form(%{"body" => ""}, as: :message),
           message_seq: socket.assigns.message_seq + 1
         )}
      else
        {:error, :rate_limited} ->
          {:noreply,
           assign(socket,
             error_notice: "You are sending messages too quickly. Please wait a moment."
           )}

        {:error, :unauthorized} ->
          {:noreply,
           assign(socket,
             error_notice: "Your account role does not allow sending support messages."
           )}

        {:error, _reason} ->
          {:noreply,
           assign(socket, error_notice: "Could not send your message. Please try again.")}
      end
    end
  end

  def handle_event("toggle_email_form", _params, socket) do
    {:noreply, assign(socket, show_email_form?: not socket.assigns.show_email_form?)}
  end

  def handle_event("save_email", %{"visitor" => params}, socket) do
    with {:ok, session, socket} <- ensure_session(socket),
         {:ok, updated} <-
           Support.capture_visitor_email(socket.assigns.caller, session.id, params) do
      {:noreply,
       socket
       |> assign(
         session: updated,
         show_email_form?: false,
         error_notice: nil,
         email_form:
           to_form(
             %{"email" => updated.visitor_email || "", "name" => updated.visitor_name || ""},
             as: :visitor
           )
       )}
    else
      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, email_form: to_form(cs, as: :visitor))}

      {:error, _reason} ->
        {:noreply, assign(socket, error_notice: "Could not save your email address.")}
    end
  end

  def handle_event("toggle_ticket_form", _params, socket) do
    opening? = not socket.assigns.show_ticket_form?
    existing_email = socket.assigns.session && socket.assigns.session.visitor_email

    {:noreply,
     assign(socket,
       show_ticket_form?: opening?,
       show_sessions?: false,
       error_notice: nil,
       ticket_form:
         to_form(%{"subject" => "", "description" => "", "email" => existing_email || ""},
           as: :ticket
         )
     )}
  end

  def handle_event("toggle_sessions", _params, socket) do
    opening? = not socket.assigns.show_sessions?

    sessions =
      if opening?, do: Support.list_customer_sessions(socket.assigns.caller, limit: 15), else: []

    {:noreply,
     assign(socket,
       show_sessions?: opening?,
       show_ticket_form?: false,
       sessions: sessions,
       error_notice: nil
     )}
  end

  def handle_event("select_session", %{"id" => session_id}, socket) do
    case Support.get_customer_session(socket.assigns.caller, session_id) do
      {:ok, session} ->
        {:noreply, switch_session(socket, session)}

      {:error, :not_found} ->
        {:noreply, assign(socket, error_notice: "That chat session is no longer available.")}
    end
  end

  def handle_event("new_chat", _params, socket) do
    case Support.start_new_session(socket.assigns.caller,
           start_path: socket.assigns.start_path,
           cookies: socket.assigns.ga_cookies
         ) do
      {:ok, session} ->
        {:noreply, switch_session(socket, session)}

      {:error, :rate_limited} ->
        {:noreply,
         assign(socket,
           error_notice: "You are starting chats too quickly. Please wait a moment."
         )}

      {:error, :unauthorized} ->
        {:noreply,
         assign(socket,
           error_notice: "Your account role does not allow starting support chats."
         )}

      {:error, _reason} ->
        {:noreply, assign(socket, error_notice: "Could not start a new chat. Please try again.")}
    end
  end

  def handle_event("create_ticket", %{"ticket" => params}, socket) do
    with {:ok, session, socket} <- ensure_session(socket),
         {:ok, session} <-
           maybe_capture_ticket_email(socket.assigns.caller, session, params["email"]),
         {:ok, ticket, _sys_msg} <-
           Support.create_ticket_from_chat({:customer, socket.assigns.caller}, session.id, %{
             subject: params["subject"],
             description: params["description"],
             requester_email: params["email"]
           }) do
      {:noreply,
       socket
       |> assign(
         session: session,
         tickets: [ticket | Enum.reject(socket.assigns.tickets, &(&1.id == ticket.id))],
         show_ticket_form?: false,
         error_notice: nil,
         ticket_form: to_form(%{"subject" => "", "description" => "", "email" => ""}, as: :ticket)
       )}
    else
      {:error, :email_required} ->
        {:noreply,
         assign(socket,
           error_notice: "Please enter your email address so we can follow up on your ticket.",
           ticket_form: to_form(params, as: :ticket)
         )}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, ticket_form: to_form(cs, as: :ticket))}

      {:error, :unauthorized} ->
        {:noreply,
         assign(socket,
           error_notice: "Your account role does not allow creating support tickets."
         )}

      {:error, _reason} ->
        {:noreply, assign(socket, error_notice: "Could not create the support ticket.")}
    end
  end

  @impl true
  def handle_info({:open_session, session_id}, socket) do
    case Support.get_customer_session(socket.assigns.caller, session_id) do
      {:ok, session} ->
        {:noreply,
         socket
         |> switch_session(session)
         |> assign(open?: true, unread?: false)}

      {:error, :not_found} ->
        {:noreply, socket}
    end
  end

  def handle_info(
        {:message_created, %Message{visibility: :public, session_id: sid} = msg},
        %{assigns: %{session: %Session{id: sid}}} = socket
      ) do
    unread? = not socket.assigns.open? and msg.sender_type in [:admin, :bot]

    socket =
      socket
      |> assign(messages_empty?: false, unread?: unread? or socket.assigns.unread?)
      |> maybe_clear_bot_stream(msg)
      |> maybe_refresh_tickets(msg)
      |> stream_insert(:messages, msg)

    {:noreply, socket}
  end

  def handle_info({:message_created, _other}, socket), do: {:noreply, socket}

  def handle_info(
        {:session_updated, %Session{id: sid} = session},
        %{assigns: %{session: %Session{id: sid}}} = socket
      ) do
    {:noreply, assign(socket, session: session)}
  end

  def handle_info({:session_updated, _other}, socket), do: {:noreply, socket}

  def handle_info({:bot_stream_start, stream_id}, socket) do
    {:noreply, assign(socket, bot_stream_id: stream_id, bot_stream_text: "")}
  end

  def handle_info(
        {:bot_stream_chunk, stream_id, delta},
        %{assigns: %{bot_stream_id: stream_id}} = socket
      ) do
    {:noreply, assign(socket, bot_stream_text: (socket.assigns.bot_stream_text || "") <> delta)}
  end

  def handle_info({:bot_stream_chunk, _other, _delta}, socket), do: {:noreply, socket}

  def handle_info({:bot_stream_end, stream_id}, %{assigns: %{bot_stream_id: stream_id}} = socket) do
    {:noreply, assign(socket, bot_stream_id: nil, bot_stream_text: nil)}
  end

  def handle_info({:bot_stream_end, _other}, socket), do: {:noreply, socket}

  def handle_info(_other, socket), do: {:noreply, socket}

  @impl true
  def render(%{hidden?: true} = assigns), do: ~H""

  def render(assigns) do
    ~H"""
    <div id="support-widget-root" class="fixed right-4 bottom-4 z-50 flex flex-col items-end gap-2">
      <section
        :if={@open?}
        id="support-widget-panel"
        role="dialog"
        aria-label="Support chat"
        class="flex h-[32rem] max-h-[calc(100vh-5rem)] w-[calc(100vw-2rem)] max-w-sm flex-col overflow-hidden rounded-md border border-base-300 bg-base-100 shadow-lg"
      >
        <header class="flex items-center justify-between gap-2 border-b border-base-300 bg-base-200 px-3 py-2.5">
          <div class="flex min-w-0 items-center gap-2">
            <.icon name="hero-chat-bubble-left-right-mini" class="size-4 shrink-0 text-primary" />
            <span class="shrink-0 text-sm font-semibold">Support</span>
            <.status_badge
              :if={@session}
              id="support-widget-mode"
              kind={if(@session.responder_mode == :bot, do: "primary", else: "neutral")}
              dot
            >
              {if @session.responder_mode == :bot, do: "AI", else: "Human"}
            </.status_badge>
          </div>
          <div class="flex shrink-0 items-center gap-1">
            <.button
              id="support-widget-sessions-toggle"
              type="button"
              variant="ghost"
              size="sm"
              phx-click="toggle_sessions"
              aria-label="Chat history"
              aria-expanded={to_string(@show_sessions?)}
              icon="hero-clock-mini"
            >
              <span class="sr-only">Chats</span>
            </.button>
            <.button
              id="support-widget-new-ticket"
              type="button"
              variant="ghost"
              size="sm"
              phx-click="toggle_ticket_form"
              icon="hero-ticket-mini"
            >
              Ticket
            </.button>
            <.button
              id="support-widget-close"
              type="button"
              variant="ghost"
              size="sm"
              phx-click="close_widget"
              aria-label="Close support chat"
              icon="hero-x-mark-mini"
            >
              <span class="sr-only">Close</span>
            </.button>
          </div>
        </header>

        <div
          :if={@show_sessions?}
          id="support-widget-sessions-drawer"
          class="border-b border-base-300 bg-base-200/40 px-3 py-2.5"
        >
          <div class="mb-2 flex items-center justify-between gap-2">
            <span class="font-mono text-[11px] font-semibold uppercase tracking-wider text-muted">
              Conversations
            </span>
            <.button
              id="support-widget-new-chat"
              type="button"
              variant="soft"
              size="sm"
              phx-click="new_chat"
              icon="hero-plus-mini"
            >
              New chat
            </.button>
          </div>
          <div :if={@sessions == []} class="py-2 text-xs text-muted">
            No previous chats yet.
          </div>
          <div :if={@sessions != []} class="max-h-44 space-y-1 overflow-y-auto">
            <button
              :for={item <- @sessions}
              id={"support-widget-session-#{item.id}"}
              type="button"
              phx-click="select_session"
              phx-value-id={item.id}
              class={[
                "flex w-full items-center justify-between gap-2 rounded border px-2.5 py-1.5 text-left text-xs transition-colors",
                if(@session && @session.id == item.id,
                  do: "border-primary bg-base-100 font-medium text-base-content",
                  else: "border-base-300 bg-base-100/70 text-base-content hover:bg-base-100"
                )
              ]}
            >
              <span class="flex items-center gap-1.5">
                <span class="font-mono">{item.short_code}</span>
                <.status_badge kind={status_badge_kind(item.status)}>
                  {humanize_enum(item.status)}
                </.status_badge>
              </span>
              <time class="font-mono text-[11px] text-muted">
                {format_timestamp(item.last_message_at || item.inserted_at)}
              </time>
            </button>
          </div>
        </div>

        <div
          :if={@tickets != []}
          id="support-widget-tickets"
          class="flex flex-wrap items-center gap-1.5 border-b border-base-300 bg-base-200/50 px-3 py-1.5"
        >
          <span class="font-mono text-[11px] uppercase tracking-wider text-muted">Tickets</span>
          <%= for ticket <- @tickets do %>
            <%= if @current_account do %>
              <.link
                id={"support-widget-ticket-#{ticket.id}"}
                href={"/dashboard/accounts/#{@current_account.slug}/support/tickets/#{ticket.id}"}
                class="inline-flex items-center gap-1 text-xs text-primary hover:underline"
              >
                <.tag>{Ticket.formatted_number(ticket)}</.tag>
                <.status_badge kind={status_badge_kind(ticket.status)}>
                  {humanize_enum(ticket.status)}
                </.status_badge>
              </.link>
            <% else %>
              <span id={"support-widget-ticket-#{ticket.id}"} class="inline-flex items-center gap-1">
                <.tag>{Ticket.formatted_number(ticket)}</.tag>
                <.status_badge kind={status_badge_kind(ticket.status)}>
                  {humanize_enum(ticket.status)}
                </.status_badge>
              </span>
            <% end %>
          <% end %>
        </div>

        <div :if={@error_notice} class="border-b border-base-300 px-3 py-2">
          <.notice id="support-widget-error" kind="error">{@error_notice}</.notice>
        </div>

        <div
          :if={@show_ticket_form?}
          id="support-widget-ticket-drawer"
          class="border-b border-base-300 bg-base-200/40 px-3 py-3"
        >
          <.form
            for={@ticket_form}
            id="support-widget-ticket-form"
            phx-submit="create_ticket"
            class="space-y-2.5"
          >
            <div class="flex items-center justify-between">
              <span class="font-mono text-[11px] font-semibold uppercase tracking-wider text-muted">
                Create support ticket
              </span>
              <button
                type="button"
                phx-click="toggle_ticket_form"
                class="text-xs text-muted hover:text-base-content"
              >
                Cancel
              </button>
            </div>
            <.input
              :if={needs_email?(@current_scope, @session)}
              field={@ticket_form[:email]}
              type="email"
              label="Your email"
              placeholder="you@example.com"
              required
            />
            <.input
              field={@ticket_form[:subject]}
              type="text"
              label="Subject"
              placeholder="Brief summary of the issue"
              required
            />
            <.input
              field={@ticket_form[:description]}
              type="textarea"
              label="Details"
              rows="2"
              placeholder="What happened?"
              required
            />
            <div class="flex justify-end">
              <.button
                id="support-widget-ticket-submit"
                type="submit"
                variant="primary"
                size="sm"
                phx-disable-with="Creating…"
              >
                Create ticket
              </.button>
            </div>
          </.form>
        </div>

        <div class="flex-1 space-y-3 overflow-y-auto px-3 py-3">
          <div
            :if={@messages_empty? and is_nil(@bot_stream_text)}
            id="support-widget-empty"
            class="py-6 text-center text-sm text-muted"
          >
            Ask a question or report an issue to start chatting.
          </div>

          <div id="support-widget-messages" phx-update="stream" class="space-y-3">
            <div :for={{dom_id, msg} <- @streams.messages} id={dom_id}>
              <%= if msg.sender_type == :system do %>
                <div class="rounded border border-base-300 bg-base-200 px-2.5 py-1.5 text-center font-mono text-xs text-muted">
                  {msg.body}
                </div>
              <% else %>
                <.message
                  align={if(msg.sender_type == :customer, do: "end", else: "start")}
                  avatar={sender_display(msg)}
                >
                  <:header>
                    <span>{sender_display(msg)}</span>
                    <time class="font-mono text-[11px] text-muted">
                      {format_timestamp(msg.inserted_at)}
                    </time>
                  </:header>
                  <.bubble
                    variant={bubble_variant(msg)}
                    align={if(msg.sender_type == :customer, do: "end", else: "start")}
                  >
                    {msg.body}
                  </.bubble>
                </.message>
              <% end %>
            </div>
          </div>

          <div :if={@bot_stream_text != nil} id="support-widget-bot-stream">
            <.message align="start" avatar="AI">
              <:header>
                <span>AI assistant</span>
                <.spinner label="Typing" class="size-3" />
              </:header>
              <.bubble variant="ghost" align="start">
                {if @bot_stream_text == "", do: "Thinking…", else: @bot_stream_text}
              </.bubble>
            </.message>
          </div>
        </div>

        <div
          :if={@session && @session.status == :closed}
          id="support-widget-closed-banner"
          class="flex items-center justify-between gap-2 border-t border-base-300 bg-base-200/60 px-3 py-1.5 text-xs text-muted"
        >
          <span>Chat closed. Send a message to reopen.</span>
          <.button
            id="support-widget-closed-new-chat"
            type="button"
            variant="ghost"
            size="sm"
            phx-click="new_chat"
          >
            New chat
          </.button>
        </div>

        <div
          :if={@show_email_form? and needs_email?(@current_scope, @session)}
          id="support-widget-email-banner"
          class="border-t border-base-300 bg-base-200/60 px-3 py-2"
        >
          <.form
            for={@email_form}
            id="support-widget-email-form"
            phx-submit="save_email"
            class="flex items-end gap-2"
          >
            <div class="min-w-0 flex-1 [&_.ui-field]:mb-0">
              <.input
                field={@email_form[:email]}
                type="email"
                label="Email for follow-up"
                placeholder="you@example.com"
                required
              />
            </div>
            <.button id="support-widget-email-submit" type="submit" variant="soft" size="sm">
              Save
            </.button>
          </.form>
        </div>

        <.form
          for={@message_form}
          id="support-widget-message-form"
          phx-submit="send_message"
          class="flex items-center gap-2 border-t border-base-300 bg-base-100 p-2.5"
        >
          <div class="min-w-0 flex-1 [&_.ui-field]:mb-0">
            <.input
              id={"support-widget-message-input-#{@message_seq}"}
              field={@message_form[:body]}
              type="text"
              aria-label="Message"
              placeholder="Write a message…"
              autocomplete="off"
            />
          </div>
          <.button
            id="support-widget-send"
            type="submit"
            variant="primary"
            phx-disable-with="…"
          >
            Send
          </.button>
        </.form>
      </section>

      <.button
        id="support-widget-launcher"
        type="button"
        variant="primary"
        phx-click="toggle_widget"
        aria-label={if(@open?, do: "Close support chat", else: "Open support chat")}
        aria-expanded={to_string(@open?)}
        icon={if(@open?, do: "hero-x-mark-mini", else: "hero-chat-bubble-left-right-mini")}
        class="relative shadow-md"
      >
        Support
        <span
          :if={@unread?}
          id="support-widget-unread"
          aria-label="Unread support messages"
          class="ml-1 inline-block size-2 rounded-full bg-error"
        />
      </.button>
    </div>
    """
  end

  defp resolve_caller(session) do
    case session["user_token"] do
      token when is_binary(token) ->
        case Accounts.get_user_by_session_token(token) do
          {user, _authenticated_at} ->
            scope = Scope.for_user(user)
            {scope, account} = maybe_load_account_scope(scope, session["current_account_id"])
            {scope, scope, account}

          _ ->
            anon = build_anon_caller(session)
            {anon, nil, nil}
        end

      _ ->
        anon = build_anon_caller(session)
        {anon, nil, nil}
    end
  end

  defp maybe_load_account_scope(scope, nil), do: {scope, nil}

  defp maybe_load_account_scope(scope, account_id) do
    case Repo.get(Account, account_id) do
      %Account{} = account ->
        case Authorization.load_scope(scope, account) do
          {:ok, loaded} -> {loaded, account}
          _ -> {scope, nil}
        end

      nil ->
        {scope, nil}
    end
  end

  defp build_anon_caller(session) do
    %{
      visitor_token: session[VisitorToken.session_key()] || VisitorToken.generate(),
      ip: session["client_ip"],
      cookies: session["ga_cookies"] || %{},
      start_path: session["start_path"]
    }
  end

  defp ensure_session(%{assigns: %{session: %Session{} = session}} = socket) do
    {:ok, session, socket}
  end

  defp ensure_session(socket) do
    case Support.get_or_create_session(socket.assigns.caller,
           start_path: socket.assigns.start_path,
           cookies: socket.assigns.ga_cookies
         ) do
      {:ok, session} ->
        if connected?(socket), do: PubSub.subscribe(PubSub.session_topic(session.id))
        {:ok, session, assign(socket, session: session)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_capture_ticket_email(_caller, %Session{user_id: uid} = session, _email)
       when not is_nil(uid),
       do: {:ok, session}

  defp maybe_capture_ticket_email(_caller, %Session{visitor_email: existing} = session, _email)
       when is_binary(existing) and existing != "",
       do: {:ok, session}

  defp maybe_capture_ticket_email(caller, session, email) when is_binary(email) do
    if String.trim(email) == "" do
      {:ok, session}
    else
      Support.capture_visitor_email(caller, session.id, %{email: email})
    end
  end

  defp maybe_capture_ticket_email(_caller, session, _email), do: {:ok, session}

  defp load_messages(socket, nil), do: stream(socket, :messages, [], reset: true)

  defp load_messages(socket, %Session{id: session_id}) do
    messages = Support.list_public_messages(session_id)

    socket
    |> assign(messages_empty?: messages == [])
    |> stream(:messages, messages, reset: true)
  end

  defp switch_session(socket, %Session{} = new_session) do
    prev = socket.assigns.session
    if connected?(socket), do: swap_session_subscription(prev, new_session)

    socket
    |> assign(
      session: new_session,
      tickets: Support.list_session_tickets(new_session.id),
      bot_stream_id: nil,
      bot_stream_text: nil,
      show_sessions?: false,
      show_ticket_form?: false,
      error_notice: nil
    )
    |> load_messages(new_session)
  end

  defp subscribe_on_mount(active, scope) do
    if active, do: PubSub.subscribe(PubSub.session_topic(active.id))

    if match?(%Scope{user: %{id: _}}, scope) do
      PubSub.subscribe(PubSub.user_widget_topic(scope.user.id))
    end
  end

  defp swap_session_subscription(%Session{id: same_id}, %Session{id: same_id}), do: :ok

  defp swap_session_subscription(prev, %Session{id: new_id}) do
    if prev, do: PubSub.unsubscribe(PubSub.session_topic(prev.id))
    PubSub.subscribe(PubSub.session_topic(new_id))
  end

  defp maybe_clear_bot_stream(socket, %Message{sender_type: :bot}) do
    assign(socket, bot_stream_id: nil, bot_stream_text: nil)
  end

  defp maybe_clear_bot_stream(socket, _msg), do: socket

  defp maybe_refresh_tickets(socket, %Message{
         sender_type: :system,
         metadata: %{"event" => "ticket_created"}
       }) do
    case socket.assigns.session do
      %Session{id: id} -> assign(socket, tickets: Support.list_session_tickets(id))
      _ -> socket
    end
  end

  defp maybe_refresh_tickets(socket, _msg), do: socket

  defp needs_email?(%Scope{user: %{id: _}}, _session), do: false

  defp needs_email?(_scope, %Session{visitor_email: email}) when is_binary(email) and email != "",
    do: false

  defp needs_email?(_scope, _session), do: true

  defp sender_display(%Message{sender_type: :customer}), do: "You"

  defp sender_display(%Message{sender_type: :bot, sender_label: label}),
    do: label || "AI assistant"

  defp sender_display(%Message{sender_type: :admin, sender_label: label}), do: label || "Support"
  defp sender_display(%Message{}), do: "System"

  defp bubble_variant(%Message{sender_type: :customer}), do: "primary"
  defp bubble_variant(%Message{sender_type: :bot}), do: "ghost"
  defp bubble_variant(_), do: "neutral"
end
