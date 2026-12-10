defmodule GoodBase.SupportWeb.Admin.TicketsLive.Show do
  @moduledoc """
  Superadmin ticket detail view at `/admin/support/tickets/:id`.
  """
  use GoodBase.SupportWeb, :live_view

  import Ecto.Query

  alias GoodBase.Accounts.User
  alias GoodBase.Repo
  alias GoodBase.Support
  alias GoodBase.Support.{PubSub, Ticket, TicketEntry}
  alias GoodBase.SupportWeb.Admin.SubNav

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

        {:ok,
         socket
         |> assign(
           page_title: "#{Ticket.formatted_number(ticket)} · Support",
           ticket: ticket,
           entries_empty?: entries == [],
           session_messages: session_messages,
           admin_options: list_superadmin_options(),
           controls_form: controls_form(ticket),
           reply_form: to_form(%{"body" => "", "visibility" => "public"}, as: :reply)
         )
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

  def handle_event("send_reply", %{"reply" => params}, socket) do
    visibility = if params["visibility"] == "internal", do: :internal, else: :public

    case Support.reply_to_ticket_as_admin(
           socket.assigns.current_scope,
           socket.assigns.ticket.id,
           %{body: params["body"]},
           visibility: visibility
         ) do
      {:ok, _entry, _ticket} ->
        {:noreply,
         assign(socket,
           reply_form:
             to_form(%{"body" => "", "visibility" => params["visibility"] || "public"},
               as: :reply
             )
         )}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, reply_form: to_form(cs, as: :reply))}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not post reply.")}
    end
  end

  @impl true
  def handle_info({:ticket_entry_created, %TicketEntry{} = entry}, socket) do
    {:noreply,
     socket
     |> assign(entries_empty?: false)
     |> stream_insert(:entries, entry)}
  end

  def handle_info({:ticket_updated, %Ticket{} = ticket}, socket) do
    {:ok, full} = Support.get_admin_ticket(socket.assigns.current_scope, ticket.id)
    {:noreply, assign(socket, ticket: full, controls_form: controls_form(full))}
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
                            {format_timestamp(entry.inserted_at)}
                          </time>
                        </:header>
                        <.bubble
                          variant={entry_bubble_variant(entry)}
                          align={if(entry.author_type == :admin, do: "end", else: "start")}
                        >
                          {entry.body}
                        </.bubble>
                      </.message>
                    <% else %>
                      <div class="rounded border border-base-300 bg-base-200 px-3 py-1.5 font-mono text-xs text-muted">
                        {format_change_entry(entry)} · {format_timestamp(entry.inserted_at)}
                      </div>
                    <% end %>
                  </div>
                </div>

                <div class="border-t border-base-300 pt-4">
                  <.form
                    for={@reply_form}
                    id="admin-ticket-reply-form"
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
                    <.input
                      field={@reply_form[:body]}
                      type="textarea"
                      label="Message"
                      rows="3"
                      placeholder="Write a reply or internal note…"
                      required
                    />
                    <div class="flex justify-end">
                      <.button
                        id="admin-ticket-reply-submit"
                        type="submit"
                        variant="primary"
                        size="sm"
                        phx-disable-with="Saving…"
                      >
                        Post
                      </.button>
                    </div>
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
                    </span>
                    <time>{format_timestamp(msg.inserted_at)}</time>
                  </div>
                  <p class="mt-1 whitespace-pre-wrap text-base-content">{msg.body}</p>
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
                  {@ticket.requester_email || (@ticket.requester_user && @ticket.requester_user.email) ||
                    "-"}
                </:item>
                <:item title="Name">{@ticket.requester_name || "-"}</:item>
                <:item title="Account">
                  {if @ticket.account,
                    do: "#{@ticket.account.name} (#{@ticket.account.slug})",
                    else: "None"}
                </:item>
                <:item title="Source">{humanize_enum(@ticket.source)}</:item>
                <:item title="Opened">{format_timestamp(@ticket.inserted_at)}</:item>
              </.list>
            </.panel>

            <.panel
              :if={@ticket.session && map_size(@ticket.session.visitor_context || %{}) > 0}
              id="admin-ticket-visitor-context"
              title="Visitor context"
              icon="hero-globe-alt"
            >
              <.list>
                <:item
                  :for={{k, v} <- Enum.sort(@ticket.session.visitor_context)}
                  title={humanize_enum(k)}
                >
                  {to_string(v)}
                </:item>
              </.list>
            </.panel>
          </div>
        </div>
      </div>
    </Layouts.admin>
    """
  end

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
end
