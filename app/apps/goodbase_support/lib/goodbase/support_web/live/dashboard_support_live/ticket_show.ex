defmodule GoodBase.SupportWeb.DashboardSupportLive.TicketShow do
  @moduledoc """
  Customer ticket detail page at
  `/dashboard/accounts/:account_slug/support/tickets/:id`.

  Renders public replies and status changes only; internal admin notes are
  never queried or broadcast here.
  """
  use GoodBase.SupportWeb, :live_view

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Support
  alias GoodBase.Support.{PubSub, Ticket, TicketEntry}

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "support:view"}}

  @impl true
  def mount(%{"id" => ticket_id}, _session, socket) do
    scope = socket.assigns.current_scope
    account = socket.assigns.current_account

    case Support.get_customer_ticket(scope, ticket_id) do
      {:ok, ticket} ->
        if connected?(socket), do: PubSub.subscribe(PubSub.ticket_topic(ticket.id))
        entries = Support.list_public_ticket_entries(ticket.id)

        can_reply? =
          Authorization.can?(scope, "support:create") and not Scope.impersonating?(scope)

        {:ok,
         socket
         |> assign(
           page_title: "#{Ticket.formatted_number(ticket)} · #{ticket.subject}",
           active_nav: :support,
           breadcrumbs: [
             %{label: account.name, href: ~p"/dashboard/accounts/#{account.slug}"},
             %{label: "Support", href: "/dashboard/accounts/#{account.slug}/support"},
             %{label: Ticket.formatted_number(ticket)}
           ],
           ticket: ticket,
           can_reply?: can_reply?,
           entries_empty?: entries == [],
           reply_form: to_form(%{"body" => ""}, as: :reply)
         )
         |> stream_configure(:entries, dom_id: &"ticket-entry-#{&1.id}")
         |> stream(:entries, entries)}

      {:error, _reason} ->
        raise GoodBaseWeb.NotFoundError
    end
  end

  @impl true
  def handle_event("send_reply", %{"reply" => %{"body" => body}}, socket) do
    case Support.reply_to_ticket_as_customer(
           socket.assigns.current_scope,
           socket.assigns.ticket.id,
           %{body: body}
         ) do
      {:ok, _entry, ticket} ->
        {:noreply,
         socket
         |> assign(ticket: ticket, reply_form: to_form(%{"body" => ""}, as: :reply))}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, reply_form: to_form(cs, as: :reply))}

      {:error, :ticket_closed} ->
        {:noreply, put_flash(socket, :error, "This ticket is closed.")}

      {:error, :impersonating} ->
        {:noreply, put_flash(socket, :error, "Cannot reply while impersonating.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "You do not have permission to reply.")}
    end
  end

  @impl true
  def handle_info({:ticket_entry_created, %TicketEntry{visibility: :public} = entry}, socket) do
    {:noreply,
     socket
     |> assign(entries_empty?: false)
     |> stream_insert(:entries, entry)}
  end

  def handle_info({:ticket_entry_created, _internal}, socket), do: {:noreply, socket}

  def handle_info({:ticket_updated, %Ticket{} = ticket}, socket) do
    {:noreply, assign(socket, ticket: ticket)}
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="dashboard-ticket-show" class="space-y-6">
      <.header icon="hero-ticket">
        <span class="inline-flex flex-wrap items-center gap-2">
          <.tag>{Ticket.formatted_number(@ticket)}</.tag>
          <span>{@ticket.subject}</span>
        </span>
        <:subtitle>
          Opened {format_timestamp(@ticket.inserted_at)}
        </:subtitle>
        <:actions>
          <.status_badge kind={status_badge_kind(@ticket.status)} dot>
            {humanize_enum(@ticket.status)}
          </.status_badge>
          <.status_badge kind={priority_badge_kind(@ticket.priority)}>
            {humanize_enum(@ticket.priority)}
          </.status_badge>
          <.button
            href={"/dashboard/accounts/#{@current_account.slug}/support"}
            variant="ghost"
            size="sm"
            icon="hero-arrow-left-mini"
          >
            Back
          </.button>
        </:actions>
      </.header>

      <.panel title="Description" icon="hero-document-text">
        <p id="customer-ticket-description" class="whitespace-pre-wrap text-sm text-base-content">
          {@ticket.description}
        </p>
      </.panel>

      <.panel title="Conversation" icon="hero-chat-bubble-left-right">
        <div class="space-y-4">
          <div :if={@entries_empty?} id="customer-ticket-entries-empty" class="text-sm text-muted">
            No replies yet. Our support team will respond here.
          </div>

          <div id="customer-ticket-entries" phx-update="stream" class="space-y-3">
            <div :for={{dom_id, entry} <- @streams.entries} id={dom_id}>
              <%= if entry.kind == :comment do %>
                <.message
                  align={if(entry.author_type == :customer, do: "end", else: "start")}
                  avatar={entry_author(entry)}
                >
                  <:header>
                    <span>{entry_author(entry)}</span>
                    <time class="font-mono text-[11px] text-muted">
                      {format_timestamp(entry.inserted_at)}
                    </time>
                  </:header>
                  <.bubble
                    variant={if(entry.author_type == :customer, do: "primary", else: "neutral")}
                    align={if(entry.author_type == :customer, do: "end", else: "start")}
                  >
                    {entry.body}
                  </.bubble>
                </.message>
              <% else %>
                <div class="rounded border border-base-300 bg-base-200 px-3 py-1.5 font-mono text-xs text-muted">
                  Status changed from {humanize_enum(entry.metadata["from"])} to {humanize_enum(
                    entry.metadata["to"]
                  )} · {format_timestamp(entry.inserted_at)}
                </div>
              <% end %>
            </div>
          </div>

          <div :if={@can_reply? and @ticket.status != :closed} class="border-t border-base-300 pt-4">
            <.form
              for={@reply_form}
              id="customer-ticket-reply-form"
              phx-submit="send_reply"
              class="space-y-3"
            >
              <.input
                field={@reply_form[:body]}
                type="textarea"
                label="Reply"
                rows="3"
                placeholder="Add a reply…"
                required
              />
              <div class="flex justify-end">
                <.button
                  id="customer-ticket-reply-submit"
                  type="submit"
                  variant="primary"
                  size="sm"
                  phx-disable-with="Sending…"
                >
                  Send reply
                </.button>
              </div>
            </.form>
          </div>
        </div>
      </.panel>
    </div>
    """
  end

  defp entry_author(%TicketEntry{author_type: :customer, author_user: %{email: email}}), do: email
  defp entry_author(%TicketEntry{author_type: :customer}), do: "You"
  defp entry_author(%TicketEntry{author_type: :admin}), do: "Support"
  defp entry_author(%TicketEntry{author_type: :bot}), do: "AI assistant"
  defp entry_author(_), do: "System"
end
