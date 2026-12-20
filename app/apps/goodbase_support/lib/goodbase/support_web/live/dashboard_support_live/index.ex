defmodule GoodBase.SupportWeb.DashboardSupportLive.Index do
  @moduledoc """
  Account member support hub at `/dashboard/accounts/:account_slug/support`:
  lists the member's (or account's, with `support:manage`) tickets with
  `LiveFilter`, lets members with `support:create` open a new ticket, and shows
  recent support chat sessions.
  """
  use GoodBase.SupportWeb, :live_view

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Support
  alias GoodBase.Support.{PubSub, ReportedContext, Ticket}
  alias GoodBaseWeb.Format
  alias GoodBaseWeb.LiveFilterParams
  alias GoodBaseWeb.Storage.Upload

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "support:view"}}

  @statuses ~w(open in_progress waiting_on_customer resolved closed)
  @priorities ~w(low normal high urgent)

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    account = socket.assigns.current_account

    can_create? =
      Authorization.can?(scope, "support:create") and not Scope.impersonating?(scope)

    uploader = if can_create?, do: resolve_support_uploader(), else: nil
    uploads_ready? = not is_nil(uploader)

    user_agent = if connected?(socket), do: get_connect_info(socket, :user_agent), else: nil
    diagnostic_id = Logger.metadata()[:request_id]

    socket =
      socket
      |> assign(
        page_title: "Support",
        active_nav: :support,
        breadcrumbs: [
          %{label: account.name, href: ~p"/dashboard/accounts/#{account.slug}"},
          %{label: "Support"}
        ],
        can_create?: can_create?,
        storage_enabled?: uploads_ready?,
        user_agent: user_agent,
        diagnostic_id: diagnostic_id,
        tickets: [],
        chats: Support.list_customer_sessions(scope, limit: 10),
        ticket_form: default_ticket_form()
      )
      |> maybe_allow_attachments(uploader)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    config = filter_config()

    {parsed, _other} =
      params |> LiveFilterParams.string_params() |> LiveFilter.from_params(config)

    filters = LiveFilterParams.offered_filters(parsed)

    {:ok, tickets} =
      Support.list_customer_tickets(socket.assigns.current_scope, filter_opts(filters))

    {:noreply,
     socket
     |> LiveFilter.init(config, filters)
     |> assign(tickets: tickets)}
  end

  @impl true
  def handle_info({:livefilter, :updated, params}, socket) do
    account = socket.assigns.current_account

    {:noreply,
     push_patch(socket,
       to: "/dashboard/accounts/#{account.slug}/support?#{URI.encode_query(params)}"
     )}
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  @impl true
  def handle_event("validate_ticket", %{"ticket" => params}, socket) do
    {:noreply, assign(socket, ticket_form: to_form(params, as: :ticket))}
  end

  def handle_event("cancel_attachment", %{"ref" => ref, "name" => "attachments"}, socket) do
    if socket.assigns.storage_enabled? do
      {:noreply,
       Upload.cancel_storage_upload(socket, :attachments, ref, socket.assigns.current_scope)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("create_ticket", %{"ticket" => params}, socket) do
    account = socket.assigns.current_account
    scope = socket.assigns.current_scope

    with {:ok, attachments, socket} <- consume_dashboard_attachments(socket, scope),
         attrs =
           params
           |> Map.put("user_agent", socket.assigns.user_agent)
           |> Map.put(
             "diagnostic_id",
             Logger.metadata()[:request_id] || socket.assigns.diagnostic_id
           )
           |> Map.put("attachments", attachments),
         {:ok, ticket} <- Support.create_ticket_from_dashboard(scope, attrs) do
      {:noreply,
       socket
       |> put_flash(:info, "Created ticket #{Ticket.formatted_number(ticket)}.")
       |> push_navigate(to: "/dashboard/accounts/#{account.slug}/support/tickets/#{ticket.id}")}
    else
      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, ticket_form: to_form(cs, as: :ticket))}

      {:error, :impersonating} ->
        {:noreply,
         put_flash(socket, :error, "Support tickets cannot be created while impersonating.")}

      {:error, :unauthorized} ->
        {:noreply,
         put_flash(socket, :error, "You do not have permission to create support tickets.")}

      {:error, :support_event_failed} ->
        {:noreply,
         socket
         |> assign(ticket_form: to_form(params, as: :ticket))
         |> put_flash(:error, "Could not create the support ticket. Please try again.")}

      {:error, _reason, socket} ->
        {:noreply,
         put_flash(socket, :error, "Could not upload the attachment. Please try again.")}
    end
  end

  def handle_event("open_chat", %{"id" => session_id}, socket) do
    scope = socket.assigns.current_scope

    case Support.get_customer_session(scope, session_id) do
      {:ok, session} ->
        PubSub.broadcast_open_session(scope.user.id, session.id)
        {:noreply, socket}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "That chat session could not be found.")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="dashboard-support-page" class="space-y-6">
      <.header icon="hero-lifebuoy">
        Support
        <:subtitle>
          Track your support tickets and recent live chats for <code>{@current_account.slug}</code>.
        </:subtitle>
        <:actions>
          <.button
            :if={@can_create?}
            id="dashboard-new-ticket-button"
            patch={"/dashboard/accounts/#{@current_account.slug}/support/tickets/new"}
            variant="primary"
            icon="hero-plus-mini"
          >
            New ticket
          </.button>
        </:actions>
      </.header>

      <div id="dashboard-support-tickets-section" class="space-y-4">
        <div id="dashboard-tickets-filters" class="flex flex-wrap items-center gap-2">
          <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
        </div>

        <.table
          id="dashboard-support-tickets"
          rows={@tickets}
          empty={@tickets == []}
          row_id={&"ticket-row-#{&1.id}"}
          row_click={
            &JS.navigate("/dashboard/accounts/#{@current_account.slug}/support/tickets/#{&1.id}")
          }
        >
          <:col :let={ticket} label="Ticket">
            <.tag>{Ticket.formatted_number(ticket)}</.tag>
          </:col>
          <:col :let={ticket} label="Subject">
            <span class="font-medium text-base-content">{ticket.subject}</span>
          </:col>
          <:col :let={ticket} label="Status">
            <.status_badge kind={status_badge_kind(ticket.status)} dot>
              {humanize_enum(ticket.status)}
            </.status_badge>
          </:col>
          <:col :let={ticket} label="Priority">
            <.status_badge kind={priority_badge_kind(ticket.priority)}>
              {humanize_enum(ticket.priority)}
            </.status_badge>
          </:col>
          <:col :let={ticket} label="Opened">
            <span class="font-mono text-xs text-muted">{Format.timestamp(ticket.inserted_at,
              empty: "-"
            )}</span>
          </:col>
          <:empty_state>
            <.empty_state icon="hero-ticket" title="No support tickets">
              Open a ticket or start a live chat if you need help from support.
            </.empty_state>
          </:empty_state>
        </.table>
      </div>

      <.panel title="Recent chats" icon="hero-chat-bubble-left-right">
        <.table
          id="dashboard-support-chats"
          rows={@chats}
          empty={@chats == []}
          row_id={&"chat-row-#{&1.id}"}
        >
          <:col :let={chat} label="Chat">
            <.tag>{chat.short_code}</.tag>
          </:col>
          <:col :let={chat} label="Status">
            <.status_badge kind={status_badge_kind(chat.status)} dot>
              {humanize_enum(chat.status)}
            </.status_badge>
          </:col>
          <:col :let={chat} label="Handler">
            <.tag>{if chat.responder_mode == :bot, do: "AI assistant", else: "Human"}</.tag>
          </:col>
          <:col :let={chat} label="Last activity">
            <span class="font-mono text-xs text-muted">
              {Format.timestamp(chat.last_message_at || chat.inserted_at, empty: "-")}
            </span>
          </:col>
          <:col :let={chat} label="">
            <.button
              id={"dashboard-open-chat-#{chat.id}"}
              type="button"
              variant="ghost"
              size="sm"
              phx-click="open_chat"
              phx-value-id={chat.id}
              icon="hero-chat-bubble-left-right-mini"
            >
              Open in widget
            </.button>
          </:col>
          <:empty_state>
            <.empty_state icon="hero-chat-bubble-left-right" title="No support chats yet">
              Use the Support button in the bottom corner to start a live chat.
            </.empty_state>
          </:empty_state>
        </.table>
      </.panel>

      <.editor_dialog
        :if={@live_action == :new_ticket and @can_create?}
        id="dashboard-new-ticket-dialog"
        title="New ticket"
        on_cancel={JS.patch("/dashboard/accounts/#{@current_account.slug}/support")}
      >
        <.form
          for={@ticket_form}
          id="dashboard-new-ticket-form"
          phx-change="validate_ticket"
          phx-submit="create_ticket"
          class="space-y-4"
        >
          <.input
            field={@ticket_form[:subject]}
            type="text"
            label="Subject"
            placeholder="Brief summary"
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
            field={@ticket_form[:reported_location]}
            type="text"
            label="Where did this happen?"
            placeholder="e.g. Billing settings, Service accounts, or a page path (optional)"
          />
          <.input
            field={@ticket_form[:description]}
            type="textarea"
            label="Description"
            rows="4"
            placeholder="Share steps, errors, or context."
            required
          />
          <.upload
            :if={@storage_enabled?}
            upload={@uploads.attachments}
            label="Attachments (optional)"
            hint="Review attached screenshots or files before submitting."
            on_cancel="cancel_attachment"
            preview
          />
          <.dialog_actions>
            <.button
              type="button"
              variant="ghost"
              phx-click={JS.patch("/dashboard/accounts/#{@current_account.slug}/support")}
            >
              Cancel
            </.button>
            <.button
              id="dashboard-new-ticket-submit"
              type="submit"
              variant="primary"
              phx-disable-with="Creating…"
            >
              New ticket
            </.button>
          </.dialog_actions>
        </.form>
      </.editor_dialog>
    </div>
    """
  end

  defp filter_config do
    [
      LiveFilter.select(:status,
        label: "Status",
        operators: [:eq],
        options: @statuses,
        always_on: true
      ),
      LiveFilter.select(:priority,
        label: "Priority",
        operators: [:eq],
        options: @priorities,
        always_on: true
      ),
      LiveFilter.text(:search,
        label: "Search",
        operators: [:ilike],
        default_operator: :ilike,
        mode: :command
      )
    ]
  end

  defp filter_opts(filters) do
    Enum.flat_map(filters, fn
      %{field: :status, operator: :eq, value: val} when is_binary(val) ->
        case Enum.find(Ticket.statuses(), &(Atom.to_string(&1) == val)) do
          nil -> []
          atom -> [status: atom]
        end

      %{field: :priority, operator: :eq, value: val} when is_binary(val) ->
        case Enum.find(Ticket.priorities(), &(Atom.to_string(&1) == val)) do
          nil -> []
          atom -> [priority: atom]
        end

      %{field: :search, operator: :ilike, value: val} when is_binary(val) and val != "" ->
        [search: val]

      _ ->
        []
    end)
  end

  defp default_ticket_form do
    to_form(
      %{"subject" => "", "description" => "", "priority" => "normal", "reported_location" => ""},
      as: :ticket
    )
  end

  defp maybe_allow_attachments(socket, nil), do: socket

  defp maybe_allow_attachments(socket, uploader) do
    Upload.allow_storage_upload(socket, :attachments, uploader, max_entries: 3)
  end

  defp consume_dashboard_attachments(socket, scope) do
    has_entries? =
      socket.assigns.storage_enabled? and
        match?(%{entries: [_ | _]}, Map.get(socket.assigns[:uploads] || %{}, :attachments))

    if has_entries? do
      case Upload.consume_storage_uploads(socket, :attachments, scope,
             metadata: %{"purpose" => "support_ticket"}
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
end
