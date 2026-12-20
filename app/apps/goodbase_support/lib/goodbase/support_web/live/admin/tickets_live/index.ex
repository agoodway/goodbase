defmodule GoodBase.SupportWeb.Admin.TicketsLive.Index do
  @moduledoc """
  Superadmin support tickets queue at `/admin/support` and
  `/admin/support/tickets/new`.
  """
  use GoodBase.SupportWeb, :live_view

  import Ecto.Query

  alias GoodBase.Accounts.{Account, User}
  alias GoodBase.Repo
  alias GoodBase.Support
  alias GoodBase.Support.{PubSub, ReportedContext, Ticket}
  alias GoodBase.SupportWeb.Admin.SubNav
  alias GoodBaseWeb.Format
  alias GoodBaseWeb.LiveFilterParams
  alias GoodBaseWeb.Storage.Upload

  @statuses ~w(open in_progress waiting_on_customer resolved closed)
  @priorities ~w(low normal high urgent)
  @sources ~w(admin dashboard chat_customer chat_admin chat_bot)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      PubSub.subscribe(PubSub.admin_tickets_topic())
      PubSub.subscribe(PubSub.admin_sessions_topic())
    end

    {:ok, stats} = Support.admin_stats(socket.assigns.current_scope)
    ticket_uploader = resolve_support_uploader()

    {:ok,
     socket
     |> assign(
       page_title: "Support · Tickets",
       stats: stats,
       tickets: [],
       filter_opts: [],
       admin_options: list_superadmin_options(),
       account_options: list_account_options(),
       ticket_uploads_ready?: not is_nil(ticket_uploader),
       ticket_form: default_ticket_form()
     )
     |> maybe_allow_ticket_uploads(ticket_uploader)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    config = filter_config(socket.assigns.admin_options, socket.assigns.account_options)

    {parsed, _other} =
      params |> LiveFilterParams.string_params() |> LiveFilter.from_params(config)

    filters = LiveFilterParams.offered_filters(parsed)
    opts = filter_opts(filters)

    {:ok, tickets} = Support.list_admin_tickets(socket.assigns.current_scope, opts)

    {:noreply,
     socket
     |> LiveFilter.init(config, filters)
     |> assign(filter_opts: opts, tickets: tickets)}
  end

  @impl true
  def handle_info({:livefilter, :updated, params}, socket) do
    {:noreply, push_patch(socket, to: "/admin/support?#{URI.encode_query(params)}")}
  end

  def handle_info({:ticket_updated, _ticket}, socket) do
    {:noreply, reload(socket)}
  end

  def handle_info({:session_updated, _session}, socket) do
    {:ok, stats} = Support.admin_stats(socket.assigns.current_scope)
    {:noreply, assign(socket, stats: stats)}
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  @impl true
  def handle_event("validate_ticket", %{"ticket" => params}, socket) do
    {:noreply, assign(socket, ticket_form: to_form(params, as: :ticket))}
  end

  def handle_event("validate_ticket", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_attachment", %{"ref" => ref, "name" => "attachments"}, socket)
      when socket.assigns.ticket_uploads_ready? do
    {:noreply,
     Upload.cancel_storage_upload(socket, :attachments, ref, socket.assigns.current_scope)}
  end

  def handle_event("cancel_attachment", _params, socket), do: {:noreply, socket}

  def handle_event("create_ticket", %{"ticket" => params}, socket) do
    scope = socket.assigns.current_scope

    with {:ok, attachments, socket} <- consume_admin_ticket_attachments(socket, scope),
         {:ok, ticket} <-
           Support.create_ticket_from_admin(scope, Map.put(params, "attachments", attachments)) do
      {:noreply,
       socket
       |> put_flash(:info, "Created ticket #{Ticket.formatted_number(ticket)}.")
       |> push_navigate(to: "/admin/support/tickets/#{ticket.id}")}
    else
      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, ticket_form: to_form(cs, as: :ticket))}

      {:error, _reason, socket} ->
        {:noreply, put_flash(socket, :error, "Could not upload attachment. Please try again.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not create ticket.")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Support"
      active={:support}
    >
      <:actions>
        <.button
          id="admin-new-ticket-button"
          patch="/admin/support/tickets/new"
          variant="primary"
          size="sm"
          icon="hero-plus-mini"
        >
          New ticket
        </.button>
      </:actions>

      <div id="admin-support-tickets-page" class="space-y-4">
        <SubNav.bar current={:tickets} />

        <.stats>
          <:stat label="Open tickets" description="Awaiting triage">
            {@stats.open_tickets}
          </:stat>
          <:stat label="In progress" description="Being worked">
            {@stats.in_progress_tickets}
          </:stat>
          <:stat label="Urgent" description="Active urgent tickets">
            {@stats.urgent_tickets}
          </:stat>
          <:stat label="Chats waiting" description="Human chats needing reply">
            {@stats.human_chats_waiting}
          </:stat>
        </.stats>

        <div id="admin-tickets-filters" class="flex flex-wrap items-center gap-2">
          <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
        </div>

        <.table
          id="admin-tickets-table"
          rows={@tickets}
          empty={@tickets == []}
          row_id={&"admin-ticket-#{&1.id}"}
          row_click={&JS.navigate("/admin/support/tickets/#{&1.id}")}
        >
          <:col :let={ticket} label="Ticket">
            <.tag>{Ticket.formatted_number(ticket)}</.tag>
          </:col>
          <:col :let={ticket} label="Subject">
            <div class="font-medium text-base-content">{ticket.subject}</div>
            <div class="font-mono text-xs text-muted">
              {ticket.requester_email || (ticket.requester_user && ticket.requester_user.email) ||
                "-"}
              <span :if={ticket.account}> · {ticket.account.name}</span>
            </div>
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
          <:col :let={ticket} label="Source">
            <.tag>{humanize_enum(ticket.source)}</.tag>
          </:col>
          <:col :let={ticket} label="Assignee">
            <span class="font-mono text-xs text-muted">
              {(ticket.assigned_admin && ticket.assigned_admin.email) || "Unassigned"}
            </span>
          </:col>
          <:col :let={ticket} label="Created">
            <span class="font-mono text-xs text-muted">
              {Format.timestamp(ticket.inserted_at, empty: "-")}
            </span>
          </:col>
          <:empty_state>
            <.empty_state icon="hero-ticket" title="No support tickets match">
              Create a new ticket or adjust the filters above.
            </.empty_state>
          </:empty_state>
        </.table>
      </div>

      <.editor_dialog
        :if={@live_action == :new}
        id="admin-new-ticket-dialog"
        title="New ticket"
        on_cancel={JS.patch("/admin/support")}
      >
        <.form
          for={@ticket_form}
          id="admin-new-ticket-form"
          phx-change="validate_ticket"
          phx-submit="create_ticket"
          class="space-y-4"
        >
          <.input
            field={@ticket_form[:requester_email]}
            type="email"
            label="Requester email"
            placeholder="customer@example.com"
            required
          />
          <.input
            field={@ticket_form[:account_id]}
            type="select"
            label="Account (optional)"
            prompt="No account"
            options={@account_options}
          />
          <.input
            field={@ticket_form[:subject]}
            type="text"
            label="Subject"
            placeholder="Short summary of the issue"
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
            field={@ticket_form[:assigned_admin_id]}
            type="select"
            label="Assignee"
            prompt="Unassigned"
            options={@admin_options}
          />
          <.input
            field={@ticket_form[:description]}
            type="textarea"
            label="Description"
            rows="4"
            placeholder="Full details for the ticket"
            required
          />
          <.upload
            :if={@ticket_uploads_ready?}
            upload={@uploads.attachments}
            label="Attachments (optional)"
            hint="Attach screenshots or files to this ticket."
            on_cancel="cancel_attachment"
            preview
          />
          <.dialog_actions>
            <.button type="button" variant="ghost" phx-click={JS.patch("/admin/support")}>
              Cancel
            </.button>
            <.button
              id="admin-new-ticket-submit"
              type="submit"
              variant="primary"
              phx-disable-with="Creating…"
            >
              New ticket
            </.button>
          </.dialog_actions>
        </.form>
      </.editor_dialog>
    </Layouts.admin>
    """
  end

  defp maybe_allow_ticket_uploads(socket, nil), do: socket

  defp maybe_allow_ticket_uploads(socket, uploader) do
    Upload.allow_storage_upload(socket, :attachments, uploader,
      max_entries: 3,
      direct: false
    )
  end

  defp consume_admin_ticket_attachments(socket, scope) do
    has_entries? =
      socket.assigns.ticket_uploads_ready? and
        match?(%{entries: [_ | _]}, Map.get(socket.assigns[:uploads] || %{}, :attachments))

    if has_entries? do
      case Upload.consume_storage_uploads(socket, :attachments, scope,
             unscoped: true,
             metadata: %{"purpose" => "support_admin_ticket"}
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

  defp reload(socket) do
    {:ok, stats} = Support.admin_stats(socket.assigns.current_scope)

    {:ok, tickets} =
      Support.list_admin_tickets(socket.assigns.current_scope, socket.assigns.filter_opts)

    assign(socket, stats: stats, tickets: tickets)
  end

  defp default_ticket_form do
    to_form(
      %{
        "requester_email" => "",
        "account_id" => "",
        "subject" => "",
        "priority" => "normal",
        "assigned_admin_id" => "",
        "description" => ""
      },
      as: :ticket
    )
  end

  defp filter_config(admin_options, account_options) do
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
      LiveFilter.select(:source,
        label: "Source",
        operators: [:eq],
        options: @sources
      ),
      LiveFilter.select(:assigned_admin_id,
        label: "Assignee",
        operators: [:eq],
        options: admin_options
      ),
      LiveFilter.select(:account_id,
        label: "Account",
        operators: [:eq],
        options: account_options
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
        find_enum_opt(:status, val, Ticket.statuses())

      %{field: :priority, operator: :eq, value: val} when is_binary(val) ->
        find_enum_opt(:priority, val, Ticket.priorities())

      %{field: :source, operator: :eq, value: val} when is_binary(val) ->
        find_enum_opt(:source, val, Ticket.sources())

      %{field: :assigned_admin_id, operator: :eq, value: val} when is_binary(val) ->
        cast_uuid_opt(:assigned_admin_id, val)

      %{field: :account_id, operator: :eq, value: val} when is_binary(val) ->
        cast_uuid_opt(:account_id, val)

      %{field: :search, operator: :ilike, value: val} when is_binary(val) and val != "" ->
        [search: val]

      _ ->
        []
    end)
  end

  defp cast_uuid_opt(key, val) do
    case Ecto.UUID.cast(val) do
      {:ok, uuid} -> [{key, uuid}]
      :error -> []
    end
  end

  defp find_enum_opt(key, val, allowed) do
    case Enum.find(allowed, &(Atom.to_string(&1) == val)) do
      nil -> []
      atom -> [{key, atom}]
    end
  end

  defp list_superadmin_options do
    from(u in User,
      where: u.superadmin == true,
      order_by: [asc: u.email],
      select: {u.email, u.id}
    )
    |> Repo.all()
  end

  defp list_account_options do
    from(a in Account, order_by: [asc: a.name], limit: 200, select: {a.name, a.id})
    |> Repo.all()
  end
end
