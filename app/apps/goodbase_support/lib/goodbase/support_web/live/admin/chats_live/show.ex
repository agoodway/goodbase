defmodule GoodBase.SupportWeb.Admin.ChatsLive.Show do
  @moduledoc """
  Superadmin live chat console at `/admin/support/chats/:id`: reply live, post
  internal notes, take over from or hand back to a bot, and create linked
  support tickets from the chat session.
  """
  use GoodBase.SupportWeb, :live_view

  alias GoodBase.Support
  alias GoodBase.Support.{Message, PubSub, ReportedContext, Session, Ticket}
  alias GoodBase.SupportWeb.Admin.{ReportedContextPanel, SubNav}
  alias GoodBaseWeb.Format
  alias GoodBaseWeb.Storage.Upload

  @impl true
  def mount(%{"id" => session_id}, _session, socket) do
    scope = socket.assigns.current_scope

    case Support.get_admin_session(scope, session_id) do
      {:ok, session} ->
        if connected?(socket), do: PubSub.subscribe(PubSub.admin_session_topic(session.id))
        {:ok, messages} = Support.list_admin_messages(scope, session.id)
        reply_uploader = resolve_support_uploader()
        reply_uploads_ready? = not is_nil(reply_uploader)
        can_attach_file? = reply_uploads_ready?

        {:ok,
         socket
         |> assign(
           page_title: "Chat #{session.short_code} · Support",
           session: session,
           context_attachments: present_session_attachments(scope, session),
           message_attachments: build_message_attachments_map(scope, messages),
           messages_empty?: messages == [],
           bot_stream_id: nil,
           bot_stream_text: nil,
           show_ticket_dialog?: false,
           reply_uploads_ready?: reply_uploads_ready?,
           can_attach_file?: can_attach_file?,
           reply_seq: 0,
           reply_form: to_form(%{"body" => "", "visibility" => "public"}, as: :reply),
           ticket_form: default_chat_ticket_form(session)
         )
         |> maybe_allow_reply_uploads(reply_uploader)
         |> stream_configure(:messages, dom_id: &"admin-chat-msg-#{&1.id}")
         |> stream(:messages, messages)}

      {:error, _reason} ->
        raise GoodBaseWeb.NotFoundError
    end
  end

  @impl true
  def handle_event("validate_reply", %{"reply" => params}, socket) do
    {:noreply, assign(socket, reply_form: to_form(params, as: :reply))}
  end

  def handle_event("validate_reply", _params, socket), do: {:noreply, socket}

  def handle_event(
        "cancel_reply_attachment",
        %{"ref" => ref, "name" => "reply_attachments"},
        socket
      )
      when socket.assigns.reply_uploads_ready? do
    {:noreply,
     Upload.cancel_storage_upload(
       socket,
       :reply_attachments,
       ref,
       socket.assigns.current_scope
     )}
  end

  def handle_event("cancel_reply_attachment", _params, socket), do: {:noreply, socket}

  def handle_event("send_reply", %{"reply" => params}, socket) do
    visibility = if params["visibility"] == "internal", do: :internal, else: :public
    trimmed = String.trim(params["body"] || "")
    has_uploads? = has_staged_reply_uploads?(socket)

    if trimmed == "" and not has_uploads? do
      {:noreply, socket}
    else
      do_send_reply(socket, params, visibility, trimmed)
    end
  end

  def handle_event("take_over", _params, socket) do
    case Support.take_over_session(socket.assigns.current_scope, socket.assigns.session.id) do
      {:ok, _session} -> {:noreply, put_flash(socket, :info, "Switched chat to human support.")}
      {:error, _} -> {:noreply, put_flash(socket, :error, "Could not take over chat.")}
    end
  end

  def handle_event("hand_to_bot", _params, socket) do
    case Support.hand_back_to_bot(socket.assigns.current_scope, socket.assigns.session.id) do
      {:ok, _session} -> {:noreply, put_flash(socket, :info, "Handed chat back to AI assistant.")}
      {:error, _} -> {:noreply, put_flash(socket, :error, "Could not hand chat to bot.")}
    end
  end

  def handle_event("close_chat", _params, socket) do
    case Support.close_session(socket.assigns.current_scope, socket.assigns.session.id) do
      {:ok, _session} -> {:noreply, put_flash(socket, :info, "Chat closed.")}
      {:error, _} -> {:noreply, put_flash(socket, :error, "Could not close chat.")}
    end
  end

  def handle_event("reopen_chat", _params, socket) do
    case Support.reopen_session(socket.assigns.current_scope, socket.assigns.session.id) do
      {:ok, _session} -> {:noreply, put_flash(socket, :info, "Chat reopened.")}
      {:error, _} -> {:noreply, put_flash(socket, :error, "Could not reopen chat.")}
    end
  end

  def handle_event("open_ticket_dialog", _params, socket) do
    {:noreply,
     assign(socket,
       show_ticket_dialog?: true,
       ticket_form: default_chat_ticket_form(socket.assigns.session)
     )}
  end

  def handle_event("close_ticket_dialog", _params, socket) do
    {:noreply, assign(socket, show_ticket_dialog?: false)}
  end

  def handle_event("create_ticket", %{"ticket" => params}, socket) do
    case Support.create_ticket_from_chat(
           {:admin, socket.assigns.current_scope},
           socket.assigns.session.id,
           params
         ) do
      {:ok, ticket, _sys_msg} ->
        {:ok, refreshed} =
          Support.get_admin_session(socket.assigns.current_scope, socket.assigns.session.id)

        {:noreply,
         socket
         |> assign(session: refreshed, show_ticket_dialog?: false)
         |> put_flash(:info, "Created ticket #{Ticket.formatted_number(ticket)}.")}

      {:error, :email_required} ->
        {:noreply,
         socket
         |> assign(ticket_form: to_form(params, as: :ticket))
         |> put_flash(:error, "Enter a requester email for this anonymous visitor.")}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, ticket_form: to_form(cs, as: :ticket))}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not create ticket from chat.")}
    end
  end

  @impl true
  def handle_info({:message_created, %Message{} = msg}, socket) do
    attachments = present_message_attachments(socket.assigns.current_scope, msg)

    socket =
      socket
      |> assign(
        messages_empty?: false,
        message_attachments:
          if(attachments == [],
            do: socket.assigns.message_attachments,
            else: Map.put(socket.assigns.message_attachments, msg.id, attachments)
          )
      )
      |> maybe_clear_bot_stream(msg)
      |> stream_insert(:messages, msg)

    {:noreply, socket}
  end

  def handle_info({:session_updated, %Session{id: id}}, socket) do
    scope = socket.assigns.current_scope
    {:ok, refreshed} = Support.get_admin_session(scope, id)

    {:noreply,
     assign(socket,
       session: refreshed,
       context_attachments: present_session_attachments(scope, refreshed)
     )}
  end

  def handle_info({:bot_stream_start, stream_id}, socket) do
    {:noreply, assign(socket, bot_stream_id: stream_id, bot_stream_text: "")}
  end

  def handle_info(
        {:bot_stream_chunk, stream_id, delta},
        %{assigns: %{bot_stream_id: stream_id}} = socket
      ) do
    {:noreply, assign(socket, bot_stream_text: (socket.assigns.bot_stream_text || "") <> delta)}
  end

  def handle_info({:bot_stream_end, stream_id}, %{assigns: %{bot_stream_id: stream_id}} = socket) do
    {:noreply, assign(socket, bot_stream_id: nil, bot_stream_text: nil)}
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title={"Chat #{@session.short_code}"}
      active={:support}
    >
      <:actions>
        <.button
          :if={@session.responder_mode == :bot}
          id="admin-chat-take-over"
          type="button"
          variant="primary"
          size="sm"
          phx-click="take_over"
          icon="hero-hand-raised-mini"
        >
          Take over from bot
        </.button>
        <.button
          :if={@session.responder_mode == :human}
          id="admin-chat-hand-to-bot"
          type="button"
          variant="outline"
          size="sm"
          phx-click="hand_to_bot"
          icon="hero-cpu-chip-mini"
        >
          Hand back to bot
        </.button>
        <.button
          id="admin-chat-new-ticket"
          type="button"
          variant="soft"
          size="sm"
          phx-click="open_ticket_dialog"
          icon="hero-ticket-mini"
        >
          Create ticket
        </.button>
        <.button
          :if={@session.status != :closed}
          id="admin-chat-close"
          type="button"
          variant="ghost"
          size="sm"
          phx-click="close_chat"
        >
          Close chat
        </.button>
        <.button
          :if={@session.status == :closed}
          id="admin-chat-reopen"
          type="button"
          variant="ghost"
          size="sm"
          phx-click="reopen_chat"
        >
          Reopen chat
        </.button>
      </:actions>

      <div id="admin-chat-show" class="space-y-4">
        <SubNav.bar current={:chats} />

        <div class="grid grid-cols-1 gap-4 lg:grid-cols-3">
          <div class="space-y-4 lg:col-span-2">
            <.panel title="Conversation" icon="hero-chat-bubble-left-right">
              <div class="space-y-4">
                <div :if={@messages_empty?} class="text-sm text-muted">
                  No messages yet.
                </div>

                <div id="admin-chat-messages" phx-update="stream" class="space-y-3">
                  <div :for={{dom_id, msg} <- @streams.messages} id={dom_id}>
                    <%= if msg.sender_type == :system do %>
                      <div class="rounded border border-base-300 bg-base-200 px-3 py-1.5 text-center font-mono text-xs text-muted">
                        {msg.body} · {Format.timestamp(msg.inserted_at, empty: "-")}
                      </div>
                    <% else %>
                      <.message
                        align={if(msg.sender_type == :admin, do: "end", else: "start")}
                        avatar={msg_author(msg)}
                      >
                        <:header>
                          <span>{msg_author(msg)}</span>
                          <.tag :if={msg.visibility == :internal}>Internal note</.tag>
                          <.tag :if={msg.sender_type == :bot}>Bot</.tag>
                          <code
                            :if={msg.sender_type == :customer && (msg.metadata || %{})["page_path"]}
                            class="font-mono text-[11px] text-muted"
                          >
                            {msg.metadata["page_path"]}
                          </code>
                          <time class="font-mono text-[11px] text-muted">
                            {Format.timestamp(msg.inserted_at, empty: "-")}
                          </time>
                        </:header>
                        <.bubble
                          variant={msg_bubble_variant(msg)}
                          align={if(msg.sender_type == :admin, do: "end", else: "start")}
                        >
                          {msg.body}
                          <.attachment_list attachments={Map.get(@message_attachments, msg.id, [])} />
                        </.bubble>
                      </.message>
                    <% end %>
                  </div>
                </div>

                <div :if={@bot_stream_text != nil} id="admin-chat-bot-stream">
                  <.message align="start" avatar="AI">
                    <:header>
                      <span>AI assistant</span>
                      <.spinner label="Generating" class="size-3" />
                    </:header>
                    <.bubble variant="ghost" align="start">
                      {if @bot_stream_text == "", do: "Thinking…", else: @bot_stream_text}
                    </.bubble>
                  </.message>
                </div>

                <div class="border-t border-base-300 pt-4">
                  <.form
                    for={@reply_form}
                    id="admin-chat-reply-form"
                    phx-change="validate_reply"
                    phx-submit="send_reply"
                    class="space-y-3"
                  >
                    <.input
                      field={@reply_form[:visibility]}
                      type="select"
                      label="Visibility"
                      options={[
                        {"Public reply (sends to customer & takes over from bot)", "public"},
                        {"Internal note (admins only)", "internal"}
                      ]}
                    />
                    <.composer
                      id="admin-chat-composer"
                      field={@reply_form[:body]}
                      input_id={"admin-chat-reply-input-#{@reply_seq}"}
                      label="Message"
                      placeholder="Write a reply or internal note…"
                      send_id="admin-chat-reply-submit"
                      attach_id="admin-chat-attach-toggle"
                      attach_icon="hero-paper-clip-mini"
                      attach_label="Attach a file"
                      hint={
                        if(@can_attach_file?,
                          do: "Enter to send · Paste or drop files",
                          else: "Enter to send"
                        )
                      }
                      upload={if @can_attach_file?, do: @uploads.reply_attachments}
                      on_cancel_upload="cancel_reply_attachment"
                    />
                  </.form>
                </div>
              </div>
            </.panel>
          </div>

          <div class="space-y-4">
            <.panel title="Session details" icon="hero-information-circle">
              <.list>
                <:item title="Status">
                  <.status_badge kind={status_badge_kind(@session.status)} dot>
                    {humanize_enum(@session.status)}
                  </.status_badge>
                </:item>
                <:item title="Handler">
                  <.status_badge kind={
                    if(@session.responder_mode == :bot, do: "primary", else: "neutral")
                  }>
                    {if @session.responder_mode == :bot, do: "AI assistant", else: "Human"}
                  </.status_badge>
                </:item>
                <:item title="Visitor">
                  <%= if @session.user do %>
                    <.link
                      id="admin-chat-user-link"
                      navigate={~p"/admin/users?#{[email: "ilike." <> @session.user.email]}"}
                      class="text-primary hover:underline"
                    >
                      {@session.user.email}
                    </.link>
                  <% else %>
                    {@session.visitor_email || @session.visitor_name || "Anonymous"}
                  <% end %>
                </:item>
                <:item title="Account">
                  <%= if @session.account do %>
                    <.link
                      id="admin-chat-account-link"
                      navigate={~p"/admin/debug-log?#{[account: "eq." <> @session.account.id]}"}
                      class="text-primary hover:underline"
                    >
                      {@session.account.name} ({@session.account.slug})
                    </.link>
                  <% else %>
                    None
                  <% end %>
                </:item>
                <:item title="Bot turns">{@session.bot_turn_count}</:item>
                <:item title="Started">{Format.timestamp(@session.inserted_at, empty: "-")}</:item>
              </.list>
            </.panel>

            <ReportedContextPanel.show
              id="admin-chat-reported-context"
              kind={:chat}
              context={@session.visitor_context || %{}}
              attachments={@context_attachments}
            />

            <.panel id="admin-chat-tickets" title="Linked tickets" icon="hero-ticket">
              <div :if={@session.tickets == []} class="text-sm text-muted">
                No tickets linked to this chat yet.
              </div>
              <ul :if={@session.tickets != []} class="space-y-2">
                <li
                  :for={ticket <- @session.tickets}
                  class="flex items-center justify-between gap-2 text-sm"
                >
                  <.link
                    href={"/admin/support/tickets/#{ticket.id}"}
                    class="truncate text-primary hover:underline"
                  >
                    <.tag>{Ticket.formatted_number(ticket)}</.tag>
                    {ticket.subject}
                  </.link>
                  <.status_badge kind={status_badge_kind(ticket.status)}>
                    {humanize_enum(ticket.status)}
                  </.status_badge>
                </li>
              </ul>
            </.panel>
          </div>
        </div>
      </div>

      <.editor_dialog
        :if={@show_ticket_dialog?}
        id="admin-chat-create-ticket-dialog"
        title="Create ticket from chat"
        on_cancel="close_ticket_dialog"
      >
        <.form
          for={@ticket_form}
          id="admin-chat-create-ticket-form"
          phx-submit="create_ticket"
          class="space-y-4"
        >
          <.input
            :if={is_nil(@session.user_id) and is_nil(@session.visitor_email)}
            field={@ticket_form[:requester_email]}
            type="email"
            label="Requester email"
            placeholder="customer@example.com"
            required
          />
          <.input
            field={@ticket_form[:subject]}
            type="text"
            label="Subject"
            placeholder="Issue summary"
            required
          />
          <.input
            field={@ticket_form[:priority]}
            type="select"
            label="Priority"
            options={[
              {"Low", "low"},
              {"Normal", "normal"},
              {"High", "high"},
              {"Urgent", "urgent"}
            ]}
          />
          <.input
            field={@ticket_form[:description]}
            type="textarea"
            label="Description"
            rows="4"
            placeholder="Details from the chat conversation"
            required
          />
          <.dialog_actions>
            <.button type="button" variant="ghost" phx-click="close_ticket_dialog">
              Cancel
            </.button>
            <.button
              id="admin-chat-create-ticket-submit"
              type="submit"
              variant="primary"
              phx-disable-with="Creating…"
            >
              Create ticket
            </.button>
          </.dialog_actions>
        </.form>
      </.editor_dialog>
    </Layouts.admin>
    """
  end

  defp do_send_reply(socket, params, visibility, trimmed) do
    with {:ok, attachments, socket} <- consume_reply_attachments(socket, visibility),
         body =
           if(trimmed == "",
             do: ReportedContext.attachment_fallback_body(attachments),
             else: trimmed
           ),
         {:ok, _msg, _session} <-
           Support.send_admin_message(
             socket.assigns.current_scope,
             socket.assigns.session.id,
             %{body: body, attachments: attachments},
             visibility: visibility
           ) do
      {:noreply,
       assign(socket,
         reply_form:
           to_form(%{"body" => "", "visibility" => params["visibility"] || "public"},
             as: :reply
           ),
         reply_seq: socket.assigns.reply_seq + 1
       )}
    else
      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, reply_form: to_form(cs, as: :reply))}

      {:error, _reason, socket} ->
        {:noreply, put_flash(socket, :error, "Could not upload attachment. Please try again.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not send message.")}
    end
  end

  defp default_chat_ticket_form(session) do
    to_form(
      %{
        "requester_email" => session.visitor_email || (session.user && session.user.email) || "",
        "subject" => "",
        "priority" => "normal",
        "description" => ""
      },
      as: :ticket
    )
  end

  defp maybe_clear_bot_stream(socket, %Message{sender_type: :bot}) do
    assign(socket, bot_stream_id: nil, bot_stream_text: nil)
  end

  defp maybe_clear_bot_stream(socket, _msg), do: socket

  defp msg_author(%Message{sender_label: label}) when is_binary(label) and label != "", do: label
  defp msg_author(%Message{sender_type: :customer}), do: "Visitor"
  defp msg_author(%Message{sender_type: :admin}), do: "Admin"
  defp msg_author(%Message{sender_type: :bot}), do: "AI assistant"
  defp msg_author(_), do: "System"

  defp msg_bubble_variant(%Message{visibility: :internal}), do: "outline"
  defp msg_bubble_variant(%Message{sender_type: :admin}), do: "primary"
  defp msg_bubble_variant(%Message{sender_type: :bot}), do: "ghost"
  defp msg_bubble_variant(_), do: "neutral"

  defp maybe_allow_reply_uploads(socket, nil), do: socket

  defp maybe_allow_reply_uploads(socket, uploader) do
    Upload.allow_storage_upload(socket, :reply_attachments, uploader,
      max_entries: 3,
      direct: false
    )
  end

  defp has_staged_reply_uploads?(socket) do
    socket.assigns.can_attach_file? and
      match?(%{entries: [_ | _]}, Map.get(socket.assigns[:uploads] || %{}, :reply_attachments))
  end

  defp consume_reply_attachments(socket, visibility) do
    if has_staged_reply_uploads?(socket) do
      meta = %{
        "purpose" => "support_admin_reply",
        "visibility" => Atom.to_string(visibility),
        "session_id" => socket.assigns.session.id
      }

      case Upload.consume_storage_uploads(
             socket,
             :reply_attachments,
             socket.assigns.current_scope,
             metadata: meta
           ) do
        {:ok, files, socket} ->
          {:ok, Enum.map(files, &ReportedContext.format_attachment/1), socket}

        {:error, reason, socket} ->
          {:error, reason, socket}
      end
    else
      {:ok, [], socket}
    end
  end

  defp present_session_attachments(scope, %Session{visitor_context: ctx}) when is_map(ctx) do
    ReportedContext.present_attachments(scope, Map.get(ctx, "attachments", []))
  end

  defp present_session_attachments(_scope, _session), do: []

  defp build_message_attachments_map(scope, messages) do
    Enum.reduce(messages, %{}, fn msg, acc ->
      case present_message_attachments(scope, msg) do
        [] -> acc
        list -> Map.put(acc, msg.id, list)
      end
    end)
  end

  defp present_message_attachments(scope, %Message{metadata: %{"attachments" => list}})
       when is_list(list) and list != [] do
    ReportedContext.present_attachments(scope, list)
  end

  defp present_message_attachments(_scope, _msg), do: []
end
