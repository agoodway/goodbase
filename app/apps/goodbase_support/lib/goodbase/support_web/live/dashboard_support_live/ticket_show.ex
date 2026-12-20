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
  alias GoodBase.Support.{PubSub, ReportedContext, Ticket, TicketEntry}
  alias GoodBaseWeb.Format
  alias GoodBaseWeb.Storage.Upload

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "support:view"}}

  @impl true
  def mount(%{"id" => ticket_id}, _session, socket) do
    scope = socket.assigns.current_scope
    account = socket.assigns.current_account

    case Support.get_customer_ticket(scope, ticket_id) do
      {:ok, ticket} ->
        if connected?(socket), do: PubSub.subscribe(PubSub.ticket_topic(ticket.id))
        entries = Support.list_public_ticket_entries(ticket.id)

        attachments =
          ReportedContext.present_public_attachments(
            Map.get(ticket.reported_context || %{}, "attachments", [])
          )

        can_reply? =
          Authorization.can?(scope, "support:create") and not Scope.impersonating?(scope)

        reply_uploader = if can_reply?, do: resolve_support_uploader(), else: nil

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
           attachments: attachments,
           entry_attachments: build_entry_attachments_map(entries),
           can_reply?: can_reply?,
           reply_uploads_ready?: not is_nil(reply_uploader),
           entries_empty?: entries == [],
           reply_form: to_form(%{"body" => ""}, as: :reply),
           reply_seq: 0
         )
         |> maybe_allow_reply_uploads(reply_uploader)
         |> stream_configure(:entries, dom_id: &"ticket-entry-#{&1.id}")
         |> stream(:entries, entries)}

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
    trimmed = String.trim(params["body"] || "")
    has_uploads? = has_staged_reply_uploads?(socket)

    if trimmed == "" and not has_uploads? do
      {:noreply, socket}
    else
      do_send_reply(socket, trimmed)
    end
  end

  @impl true
  def handle_info({:ticket_entry_created, %TicketEntry{visibility: :public} = entry}, socket) do
    attachments = ReportedContext.present_public_ticket_entry_attachments(entry)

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
          Opened {Format.timestamp(@ticket.inserted_at, empty: "-")}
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
        <div
          :if={(@ticket.reported_context || %{})["reported_location"]}
          id="customer-ticket-location"
          class="mt-3 border-t border-base-300 pt-3 text-xs text-muted"
        >
          <span class="font-mono uppercase tracking-wider">Where it happened:</span>
          <span class="ml-1 font-mono text-base-content">
            {@ticket.reported_context["reported_location"]}
          </span>
        </div>
        <div
          :if={@attachments != []}
          id="customer-ticket-attachments"
          class="mt-4 border-t border-base-300 pt-3"
        >
          <span class="block font-mono text-[11px] uppercase tracking-wider text-muted">
            Attachments
          </span>
          <.attachment_list attachments={@attachments} />
        </div>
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
                      {Format.timestamp(entry.inserted_at, empty: "-")}
                    </time>
                  </:header>
                  <.bubble
                    variant={if(entry.author_type == :customer, do: "primary", else: "neutral")}
                    align={if(entry.author_type == :customer, do: "end", else: "start")}
                  >
                    {entry.body}
                    <.attachment_list attachments={Map.get(@entry_attachments, entry.id, [])} />
                  </.bubble>
                </.message>
              <% else %>
                <div class="rounded border border-base-300 bg-base-200 px-3 py-1.5 font-mono text-xs text-muted">
                  Status changed from {humanize_enum(entry.metadata["from"])} to {humanize_enum(
                    entry.metadata["to"]
                  )} · {Format.timestamp(entry.inserted_at, empty: "-")}
                </div>
              <% end %>
            </div>
          </div>

          <div :if={@can_reply? and @ticket.status != :closed} class="border-t border-base-300 pt-4">
            <.form
              for={@reply_form}
              id="customer-ticket-reply-form"
              phx-change="validate_reply"
              phx-submit="send_reply"
              class="space-y-3"
            >
              <.composer
                id="customer-ticket-composer"
                field={@reply_form[:body]}
                input_id={"customer-ticket-reply-input-#{@reply_seq}"}
                label="Reply"
                placeholder="Add a reply…"
                send_label="Send reply"
                send_id="customer-ticket-reply-submit"
                attach_id="customer-ticket-attach-toggle"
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
    </div>
    """
  end

  defp do_send_reply(socket, trimmed) do
    scope = socket.assigns.current_scope

    with {:ok, attachments, socket} <- consume_reply_attachments(socket, scope),
         body =
           if(trimmed == "",
             do: ReportedContext.attachment_fallback_body(attachments),
             else: trimmed
           ),
         {:ok, _entry, ticket} <-
           Support.reply_to_ticket_as_customer(scope, socket.assigns.ticket.id, %{
             body: body,
             attachments: attachments
           }) do
      {:noreply,
       assign(socket,
         ticket: ticket,
         reply_form: to_form(%{"body" => ""}, as: :reply),
         reply_seq: socket.assigns.reply_seq + 1
       )}
    else
      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, reply_form: to_form(cs, as: :reply))}

      {:error, :ticket_closed} ->
        {:noreply, put_flash(socket, :error, "This ticket is closed.")}

      {:error, :impersonating} ->
        {:noreply, put_flash(socket, :error, "Cannot reply while impersonating.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "You do not have permission to reply.")}

      {:error, _reason, socket} ->
        {:noreply, put_flash(socket, :error, "Could not upload attachment. Please try again.")}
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

  defp consume_reply_attachments(socket, scope) do
    if has_staged_reply_uploads?(socket) do
      case Upload.consume_storage_uploads(socket, :reply_attachments, scope,
             metadata: %{
               "purpose" => "support_ticket_reply",
               "ticket_id" => socket.assigns.ticket.id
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

  defp build_entry_attachments_map(entries) do
    Enum.reduce(entries, %{}, fn entry, acc ->
      case ReportedContext.present_public_ticket_entry_attachments(entry) do
        [] -> acc
        presented -> Map.put(acc, entry.id, presented)
      end
    end)
  end

  defp entry_author(%TicketEntry{author_type: :customer, author_user: %{email: email}}), do: email
  defp entry_author(%TicketEntry{author_type: :customer}), do: "You"
  defp entry_author(%TicketEntry{author_type: :admin}), do: "Support"
  defp entry_author(%TicketEntry{author_type: :bot}), do: "AI assistant"
  defp entry_author(_), do: "System"
end
