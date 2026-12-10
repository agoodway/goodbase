defmodule GoodBase.SupportWeb.Admin.ChatsLive.Index do
  @moduledoc """
  Superadmin live-chat inbox at `/admin/support/chats`.
  """
  use GoodBase.SupportWeb, :live_view

  alias GoodBase.Support
  alias GoodBase.Support.{PubSub, Session}
  alias GoodBase.SupportWeb.Admin.SubNav

  @statuses ~w(open waiting_on_support waiting_on_customer closed)
  @modes ~w(human bot)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: PubSub.subscribe(PubSub.admin_sessions_topic())

    {:ok,
     socket
     |> assign(
       page_title: "Support · Live chats",
       sessions: [],
       filter_opts: []
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    config = filter_config()
    {parsed, _other} = params |> string_params() |> LiveFilter.from_params(config)
    filters = offered_filters(parsed)
    opts = filter_opts(filters)

    {:ok, sessions} = Support.list_admin_sessions(socket.assigns.current_scope, opts)

    {:noreply,
     socket
     |> LiveFilter.init(config, filters)
     |> assign(filter_opts: opts, sessions: sessions)}
  end

  @impl true
  def handle_info({:livefilter, :updated, params}, socket) do
    {:noreply, push_patch(socket, to: "/admin/support/chats?#{URI.encode_query(params)}")}
  end

  def handle_info({:session_updated, _session}, socket) do
    {:ok, sessions} =
      Support.list_admin_sessions(socket.assigns.current_scope, socket.assigns.filter_opts)

    {:noreply, assign(socket, sessions: sessions)}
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
      <div id="admin-support-chats-page" class="space-y-4">
        <SubNav.bar current={:chats} />

        <.panel title="Live chats" icon="hero-chat-bubble-left-right">
          <div class="space-y-4">
            <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />

            <.table
              id="admin-chats-table"
              rows={@sessions}
              empty={@sessions == []}
              row_id={&"admin-chat-#{&1.id}"}
              row_click={&JS.navigate("/admin/support/chats/#{&1.id}")}
            >
              <:col :let={chat} label="Chat">
                <.tag>{chat.short_code}</.tag>
              </:col>
              <:col :let={chat} label="Visitor">
                <div class="font-medium text-base-content">
                  {(chat.user && chat.user.email) || chat.visitor_email || chat.visitor_name ||
                    "Anonymous"}
                </div>
                <div :if={chat.account} class="font-mono text-xs text-muted">
                  {chat.account.name}
                </div>
              </:col>
              <:col :let={chat} label="Status">
                <.status_badge kind={status_badge_kind(chat.status)} dot>
                  {humanize_enum(chat.status)}
                </.status_badge>
              </:col>
              <:col :let={chat} label="Handler">
                <.status_badge kind={if(chat.responder_mode == :bot, do: "primary", else: "neutral")}>
                  {if chat.responder_mode == :bot, do: "AI assistant", else: "Human"}
                </.status_badge>
              </:col>
              <:col :let={chat} label="Assignee">
                <span class="font-mono text-xs text-muted">
                  {(chat.assigned_admin && chat.assigned_admin.email) || "Unassigned"}
                </span>
              </:col>
              <:col :let={chat} label="Last activity">
                <span class="font-mono text-xs text-muted">
                  {format_timestamp(chat.last_message_at || chat.inserted_at)}
                </span>
              </:col>
              <:empty_state>
                <.empty_state icon="hero-chat-bubble-left-right" title="No support chats yet">
                  Chats started from the floating support widget will appear here live.
                </.empty_state>
              </:empty_state>
            </.table>
          </div>
        </.panel>
      </div>
    </Layouts.admin>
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
      LiveFilter.select(:responder_mode,
        label: "Handler",
        operators: [:eq],
        options: @modes,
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
        find_enum_opt(:status, val, Session.statuses())

      %{field: :responder_mode, operator: :eq, value: val} when is_binary(val) ->
        find_enum_opt(:responder_mode, val, Session.responder_modes())

      %{field: :search, operator: :ilike, value: val} when is_binary(val) and val != "" ->
        [search: val]

      _ ->
        []
    end)
  end

  defp find_enum_opt(key, val, allowed) do
    case Enum.find(allowed, &(Atom.to_string(&1) == val)) do
      nil -> []
      atom -> [{key, atom}]
    end
  end
end
