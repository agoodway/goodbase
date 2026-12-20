defmodule GoodBaseWeb.Admin.AccountsLive.Index do
  @moduledoc """
  The installation's accounts, for superadmins: filter by name, slug, status,
  or permission mode, and open an account to configure it.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.Authorization.Catalog
  alias GoodBaseWeb.LiveFilterParams

  @page_size 50

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: "Accounts", catalog_count: MapSet.size(Catalog.names()))
     |> stream_configure(:accounts, dom_id: &"admin-account-#{&1.account.id}")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    config = filter_config()
    strings = LiveFilterParams.string_params(params)
    {parsed, _other_params} = LiveFilter.from_params(strings, config)
    filters = LiveFilterParams.offered_filters(parsed)

    rows =
      Accounts.list_accounts_admin(
        query: text_filter(filters, :query),
        status: parse_status(select_filter(filters, :status)),
        permission_mode: parse_permission_mode(select_filter(filters, :permission_mode)),
        limit: @page_size
      )

    {:noreply,
     socket
     |> LiveFilter.init(config, filters)
     |> assign(empty?: rows == [], catalog_count: MapSet.size(Catalog.names()))
     |> stream(:accounts, rows, reset: true)}
  end

  @impl true
  def handle_info({:livefilter, :updated, params}, socket) do
    {:noreply, push_patch(socket, to: ~p"/admin/accounts?#{params}")}
  end

  defp filter_config do
    [
      LiveFilter.text(:query,
        label: "Account",
        operators: [:ilike],
        default_operator: :ilike,
        always_on: true
      ),
      LiveFilter.select(:status,
        label: "Status",
        operators: [:eq],
        default_operator: :eq,
        options: [{"Active", "active"}, {"Suspended", "suspended"}]
      ),
      LiveFilter.select(:permission_mode,
        label: "Permissions",
        operators: [:eq],
        default_operator: :eq,
        options: [{"All", "all"}, {"Custom", "custom"}]
      )
    ]
  end

  # PostgreSQL text cannot hold U+0000.
  defp text_filter(filters, field) do
    case Enum.find(filters, &(&1.field == field)) do
      %{value: value} when is_binary(value) -> String.replace(value, <<0>>, "")
      _no_value -> ""
    end
  end

  defp select_filter(filters, field) do
    case Enum.find(filters, &(&1.field == field)) do
      %{value: value} when is_binary(value) -> value
      _no_value -> nil
    end
  end

  defp parse_status("active"), do: :active
  defp parse_status("suspended"), do: :suspended
  defp parse_status(_other), do: nil

  defp parse_permission_mode("all"), do: :all
  defp parse_permission_mode("custom"), do: :custom
  defp parse_permission_mode(_other), do: nil

  defp status_label(:active), do: "Active"
  defp status_label(:suspended), do: "Suspended"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="Accounts" active={:accounts}>
      <p class="text-sm text-muted">
        Every account on this installation. Open an account to configure which permissions its roles
        can use and manage account-level settings.
      </p>

      <div id="admin-accounts-filters" class="flex flex-wrap items-center gap-2">
        <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
      </div>

      <.table id="admin-accounts" rows={@streams.accounts}>
        <:col :let={{_id, row}} label="Account">
          <.text_link
            id={"admin-account-link-#{row.account.id}"}
            navigate={~p"/admin/accounts/#{row.account.id}"}
            class="font-medium"
          >
            {row.account.name}
          </.text_link>
        </:col>
        <:col :let={{_id, row}} label="Slug">
          <span class="font-mono text-xs text-muted">{row.account.slug}</span>
        </:col>
        <:col :let={{_id, row}} label="Status">
          <.status_badge kind={if(row.account.status == :active, do: "primary", else: "error")}>
            {status_label(row.account.status)}
          </.status_badge>
        </:col>
        <:col :let={{_id, row}} label="Members">
          <span data-role="members" class="font-mono text-xs tabular-nums">{row.member_count}</span>
        </:col>
        <:col :let={{_id, row}} label="Permissions">
          <div data-role="permissions" class="inline-flex items-center gap-2">
            <%= if row.account.permission_mode == :all do %>
              <.status_badge kind="neutral">All</.status_badge>
            <% else %>
              <.status_badge kind="primary">Custom</.status_badge>
              <span class="font-mono text-xs tabular-nums text-muted">
                {row.allowed_permission_count}/{@catalog_count}
              </span>
            <% end %>
          </div>
        </:col>
        <:col :let={{_id, row}} label="Created (UTC)">
          <span class="whitespace-nowrap font-mono text-xs tabular-nums text-muted">
            {Calendar.strftime(row.account.inserted_at, "%Y-%m-%d %H:%M")}
          </span>
        </:col>
        <:action :let={{_id, row}}>
          <.button
            id={"configure-account-#{row.account.id}"}
            navigate={~p"/admin/accounts/#{row.account.id}"}
            variant="ghost"
            size="sm"
            icon="hero-adjustments-horizontal-mini"
            aria-label={"Configure #{row.account.name}"}
          >
            Configure
          </.button>
        </:action>
      </.table>

      <.empty_state
        :if={@empty?}
        id="admin-accounts-empty"
        icon="hero-building-office"
        title="No accounts match"
      >
        Change or clear the filters.
      </.empty_state>
    </Layouts.admin>
    """
  end
end
