defmodule GoodBase.SupportWeb.Admin.TicketsLive.Show do
  @moduledoc """
  Superadmin ticket detail view at `/admin/support/tickets/:id`.
  """
  use GoodBase.SupportWeb, :live_view

  import Ecto.Query

  alias GoodBase.Accounts.User
  alias GoodBase.Repo
  alias GoodBase.Support
  alias GoodBase.Support.{Message, PubSub, ReportedContext, Ticket, TicketEntry}
  alias GoodBase.SupportWeb.Admin.{ReportedContextPanel, SubNav}
  alias GoodBaseWeb.Format
  alias GoodBaseWeb.Storage.Upload

  @impl true
  def mount(%{"id" => ticket_id}, _session, socket) do
    scope = socket.assigns.current_scope

    case Support.get_admin_ticket(scope, ticket_id) do
      {:ok, ticket} ->
        if connected?(socket), do: PubSub.subscribe(PubSub.admin_ticket_topic(ticket.id))
        {:ok, entries} = Support.list_admin_ticket_entries(scope, ticket.id)

        session_messages =
          if ticket.session_id do
            {:ok, msgs} = Support.list_admin_messages(scope, ticket.session_id)
            msgs
          else
            []
          end

        reply_uploader = resolve_support_uploader()

        {:ok,
         socket
         |> assign(
           page_title: "#{Ticket.formatted_number(ticket)} · Support",
           ticket: ticket,
           context_attachments: present_ticket_attachments(scope, ticket),
           entry_attachments: build_entry_attachments_map(scope, entries),
           session_message_attachments: build_message_attachments_map(scope, session_messages),
           reply_uploads_ready?: not is_nil(reply_uploader),
           entries_empty?: entries == [],
           session_messages: session_messages,
           admin_options: list_superadmin_options(),
           controls_form: controls_form(ticket),
           reply_form: to_form(%{"body" => "", "visibility" => "public"}, as: :reply),
           reply_seq: 0
         )
         |> maybe_allow_reply_uploads(reply_uploader)
         |> stream_configure(:entries, dom_id: &"admin-ticket-entry-#{&1.id}")
         |> stream(:entries, entries)}

      {:error, _reason} ->
        raise GoodBaseWeb.NotFoundError
    end
  end

  @impl true
  def handle_event("update_ticket", %{"ticket" => params}, socket) do
    case Support.update_ticket(socket.assigns.current_scope, socket.assigns.ticket.id, params) do
      {:ok, updated, _entries} ->
        {:noreply,
         socket
         |> assign(ticket: updated, controls_form: controls_form(updated))
         |> put_flash(:info, "Ticket updated.")}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, controls_form: to_form(cs, as: :ticket))}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not update ticket.")}
    end
  end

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

  @impl true
  def handle_info({:ticket_entry_created, %TicketEntry{} = entry}, socket) do
    attachments = present_entry_attachments(socket.assigns.current_scope, entry)

    entry_attachments =
      if attachments == [] do
        socket.assigns.entry_attachments
      else
        Map.put(socket.assigns.entry_attachments, entry.id, attachments)
      end

    {:noreply,
     socket
     |> assign(entries_empty?: false, entry_attachments: entry_attachments)
     |> stream_insert(:entries, entry)}
  end

  def handle_info({:ticket_updated, %Ticket{} = ticket}, socket) do
    scope = socket.assigns.current_scope
    {:ok, full} = Support.get_admin_ticket(scope, ticket.id)

    {:noreply,
     assign(socket,
       ticket: full,
       context_attachments: present_ticket_attachments(scope, full),
       controls_form: controls_form(full)
     )}
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title={"#{Ticket.formatted_number(@ticket)} · #{@ticket.subject}"}
      active={:support}
    >
      <:actions>
        <.button href="/admin/support" variant="ghost" size="sm" icon="hero-arrow-left-mini">
          All tickets
        </.button>
      </:actions>

      <div id="admin-ticket-show" class="space-y-4">
        <SubNav.bar current={:tickets} />

        <div class="grid grid-cols-1 gap-4 lg:grid-cols-3">
          <div class="space-y-4 lg:col-span-2">
            <.panel title="Description" icon="hero-document-text">
              <p id="admin-ticket-description" class="whitespace-pre-wrap text-sm text-base-content">
                {@ticket.description}
              </p>
            </.panel>

            <.panel title="Activity and replies" icon="hero-chat-bubble-left-right">
              <div class="space-y-4">
                <div :if={@entries_empty?} class="text-sm text-muted">
                  No replies or internal notes yet.
                </div>

                <div id="admin-ticket-entries" phx-update="stream" class="space-y-3">
                  <div :for={{dom_id, entry} <- @streams.entries} id={dom_id}>
                    <%= if entry.kind == :comment do %>
                      <.message
                        align={if(entry.author_type == :admin, do: "end", else: "start")}
                        avatar={entry_author(entry)}
                      >
                        <:header>
                          <span>{entry_author(entry)}</span>
                          <.tag :if={entry.visibility == :internal}>Internal note</.tag>
                          <time class="font-mono text-[11px] text-muted">
                            {Format.timestamp(entry.inserted_at, empty: "-")}
                          </time>
                        </:header>
                        <.bubble
                          variant={entry_bubble_variant(entry)}
                          align={if(entry.author_type == :admin, do: "end", else: "start")}
                        >
                          {entry.body}
                          <.attachment_list attachments={Map.get(@entry_attachments, entry.id, [])} />
                        </.bubble>
                      </.message>
                    <% else %>
                      <div class="rounded border border-base-300 bg-base-200 px-3 py-1.5 font-mono text-xs text-muted">
                        {format_change_entry(entry)} · {Format.timestamp(entry.inserted_at,
                          empty: "-"
                        )}
                      </div>
                    <% end %>
                  </div>
                </div>

                <div class="border-t border-base-300 pt-4">
                  <.form
                    for={@reply_form}
                    id="admin-ticket-reply-form"
                    phx-change="validate_reply"
                    phx-submit="send_reply"
                    class="space-y-3"
                  >
                    <.input
                      field={@reply_form[:visibility]}
                      type="select"
                      label="Visibility"
                      options={[
                        {"Public reply (visible to customer)", "public"},
                        {"Internal note (admins only)", "internal"}
                      ]}
                    />
                    <.composer
                      id="admin-ticket-composer"
                      field={@reply_form[:body]}
                      input_id={"admin-ticket-reply-input-#{@reply_seq}"}
                      label="Message"
                      placeholder="Write a reply or internal note…"
                      send_label="Post"
                      send_id="admin-ticket-reply-submit"
                      attach_id="admin-ticket-attach-toggle"
                      attach_icon="hero-paper-clip-mini"
                      attach_label="Attach a file"
                      hint={
                        if(@reply_uploads_ready?,
                          do: "Enter to send · Paste or drop files",
                          else: "Enter to send"
                        )
                      }
                      upload={if @reply_uploads_ready?, do: @uploads.reply_attachments}
                      on_cancel_upload="cancel_reply_attachment"
                    />
                  </.form>
                </div>
              </div>
            </.panel>

            <.panel
              :if={@ticket.session}
              id="admin-ticket-linked-chat"
              title={"Linked chat (#{@ticket.session.short_code})"}
              icon="hero-chat-bubble-left-ellipsis"
            >
              <:actions>
                <.button
                  href={"/admin/support/chats/#{@ticket.session.id}"}
                  variant="ghost"
                  size="sm"
                  icon="hero-arrow-top-right-on-square-mini"
                >
                  Open chat
                </.button>
              </:actions>
              <div class="space-y-2">
                <div :if={@session_messages == []} class="text-sm text-muted">
                  No messages in this chat session.
                </div>
                <div
                  :for={msg <- @session_messages}
                  class="rounded border border-base-300 bg-base-200/40 px-3 py-2 text-sm"
                >
                  <div class="flex items-center justify-between gap-2 font-mono text-xs text-muted">
                    <span>
                      {msg.sender_label || humanize_enum(msg.sender_type)}
                      <span :if={msg.visibility == :internal}> (internal)</span>
                      <code
                        :if={msg.sender_type == :customer && (msg.metadata || %{})["page_path"]}
                        class="ml-1.5 text-[11px]"
                      >
                        {msg.metadata["page_path"]}
                      </code>
                    </span>
                    <time>{Format.timestamp(msg.inserted_at, empty: "-")}</time>
                  </div>
                  <p class="mt-1 whitespace-pre-wrap text-base-content">{msg.body}</p>
                  <.attachment_list
                    attachments={Map.get(@session_message_attachments, msg.id, [])}
                    size={:sm}
                  />
                </div>
              </div>
            </.panel>
          </div>

          <div class="space-y-4">
            <.panel title="Properties" icon="hero-adjustments-horizontal">
              <.form
                for={@controls_form}
                id="admin-ticket-controls-form"
                phx-submit="update_ticket"
                class="space-y-3"
              >
                <.input
                  field={@controls_form[:status]}
                  type="select"
                  label="Status"
                  options={[
                    {"Open", "open"},
                    {"In progress", "in_progress"},
                    {"Waiting on customer", "waiting_on_customer"},
                    {"Resolved", "resolved"},
                    {"Closed", "closed"}
                  ]}
                />
                <.input
                  field={@controls_form[:priority]}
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
                  field={@controls_form[:assigned_admin_id]}
                  type="select"
                  label="Assignee"
                  prompt="Unassigned"
                  options={@admin_options}
                />
                <.button
                  id="admin-ticket-controls-save"
                  type="submit"
                  variant="soft"
                  size="sm"
                  class="w-full justify-center"
                >
                  Update ticket
                </.button>
              </.form>
            </.panel>

            <.panel title="Requester" icon="hero-user">
              <.list>
                <:item title="Email">
                  <%= if @ticket.requester_user do %>
                    <.link
                      id="admin-ticket-user-link"
                      navigate={~p"/admin/users?#{[email: "ilike." <> @ticket.requester_user.email]}"}
                      class="text-primary hover:underline"
                    >
                      {@ticket.requester_email || @ticket.requester_user.email}
                    </.link>
                  <% else %>
                    {@ticket.requester_email || "-"}
                  <% end %>
                </:item>
                <:item title="Name">{@ticket.requester_name || "-"}</:item>
                <:item title="Account">
                  <%= if @ticket.account do %>
                    <.link
                      id="admin-ticket-account-link"
                      navigate={~p"/admin/debug-log?#{[account: "eq." <> @ticket.account.id]}"}
                      class="text-primary hover:underline"
                    >
                      {@ticket.account.name} ({@ticket.account.slug})
                    </.link>
                  <% else %>
                    None
                  <% end %>
                </:item>
                <:item title="Source">{humanize_enum(@ticket.source)}</:item>
                <:item title="Opened">{Format.timestamp(@ticket.inserted_at, empty: "-")}</:item>
              </.list>
            </.panel>

            <ReportedContextPanel.show
              id="admin-ticket-reported-context"
              kind={:ticket}
              context={@ticket.reported_context || %{}}
              extra_context={(@ticket.session && @ticket.session.visitor_context) || %{}}
              attachments={@context_attachments}
            />
          </div>
        </div>
      </div>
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
         {:ok, _entry, _ticket} <-
           Support.reply_to_ticket_as_admin(
             socket.assigns.current_scope,
             socket.assigns.ticket.id,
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
        {:noreply, put_flash(socket, :error, "Could not post reply.")}
    end
  end

  defp maybe_allow_reply_uploads(socket, nil), do: socket

  defp maybe_allow_reply_uploads(socket, uploader) do
    Upload.allow_storage_upload(socket, :reply_attachments, uploader,
      max_entries: 3,
      direct: false
    )
  end

  defp has_staged_reply_uploads?(socket) do
    socket.assigns.reply_uploads_ready? and
      match?(%{entries: [_ | _]}, Map.get(socket.assigns[:uploads] || %{}, :reply_attachments))
  end

  defp consume_reply_attachments(socket, visibility) do
    if has_staged_reply_uploads?(socket) do
      case Upload.consume_storage_uploads(
             socket,
             :reply_attachments,
             socket.assigns.current_scope,
             unscoped: true,
             metadata: %{
               "purpose" => "support_admin_ticket_reply",
               "ticket_id" => socket.assigns.ticket.id,
               "visibility" => Atom.to_string(visibility)
             }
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

  defp build_entry_attachments_map(scope, entries) do
    Enum.reduce(entries, %{}, fn entry, acc ->
      case present_entry_attachments(scope, entry) do
        [] -> acc
        presented -> Map.put(acc, entry.id, presented)
      end
    end)
  end

  defp present_entry_attachments(scope, %TicketEntry{metadata: %{"attachments" => list}})
       when is_list(list) and list != [] do
    ReportedContext.present_attachments(scope, list)
  end

  defp present_entry_attachments(_scope, _entry), do: []

  defp controls_form(ticket) do
    to_form(
      %{
        "status" => Atom.to_string(ticket.status),
        "priority" => Atom.to_string(ticket.priority),
        "assigned_admin_id" => ticket.assigned_admin_id || ""
      },
      as: :ticket
    )
  end

  defp entry_author(%TicketEntry{author_user: %{email: email}}), do: email
  defp entry_author(%TicketEntry{author_type: :customer}), do: "Customer"
  defp entry_author(%TicketEntry{author_type: :admin}), do: "Admin"
  defp entry_author(%TicketEntry{author_type: :bot}), do: "AI assistant"
  defp entry_author(_), do: "System"

  defp entry_bubble_variant(%TicketEntry{visibility: :internal}), do: "outline"
  defp entry_bubble_variant(%TicketEntry{author_type: :admin}), do: "primary"
  defp entry_bubble_variant(_), do: "neutral"

  defp format_change_entry(%TicketEntry{kind: :status_change, metadata: m}) do
    "Status changed from #{humanize_enum(m["from"])} to #{humanize_enum(m["to"])}"
  end

  defp format_change_entry(%TicketEntry{kind: :priority_change, metadata: m}) do
    "Priority changed from #{humanize_enum(m["from"])} to #{humanize_enum(m["to"])}"
  end

  defp format_change_entry(%TicketEntry{kind: :assignment_change}) do
    "Assignee updated"
  end

  defp format_change_entry(_), do: "Ticket updated"

  defp list_superadmin_options do
    from(u in User,
      where: u.superadmin == true,
      order_by: [asc: u.email],
      select: {u.email, u.id}
    )
    |> Repo.all()
  end

  defp present_ticket_attachments(scope, %Ticket{reported_context: ctx}) when is_map(ctx) do
    ReportedContext.present_attachments(scope, Map.get(ctx, "attachments", []))
  end

  defp present_ticket_attachments(_scope, _ticket), do: []

  defp build_message_attachments_map(scope, messages) do
    Enum.reduce(messages, %{}, fn msg, acc ->
      case present_message_attachments(scope, msg) do
        [] -> acc
        presented -> Map.put(acc, msg.id, presented)
      end
    end)
  end

  defp present_message_attachments(scope, %Message{metadata: %{"attachments" => list}})
       when is_list(list) and list != [] do
    ReportedContext.present_attachments(scope, list)
  end

  defp present_message_attachments(_scope, _msg), do: []
end
