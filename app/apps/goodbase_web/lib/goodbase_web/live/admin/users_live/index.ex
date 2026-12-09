defmodule GoodBaseWeb.Admin.UsersLive.Index do
  @moduledoc """
  The installation's users, for superadmins: find one by email and act as
  them. The email filter is a LiveFilter bar and lives in the URL
  (`email=ilike.<text>`), so a search can be shared.

  "Impersonate" shows on each user the operator may impersonate
  (`GoodBase.Accounts.impersonatable_user_ids/2`: anyone but superadmins and
  themselves) and, once confirmed, posts to
  `GoodBaseWeb.ImpersonationController`, which checks again and writes the
  session.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.Accounts.Impersonation

  @page_size 50

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: "Users", impersonating: nil, trigger_impersonate: false)
     |> stream_configure(:users, dom_id: &"admin-user-#{&1.user.id}")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    config = filter_config()
    strings = Map.filter(params, fn {_key, value} -> is_binary(value) end)
    {parsed, _other_params} = LiveFilter.from_params(strings, config)
    filters = offered_filters(parsed)
    rows = Accounts.search_users(query(filters), limit: @page_size)
    ids = Enum.map(rows, & &1.user.id)

    {:noreply,
     socket
     |> LiveFilter.init(config, filters)
     |> assign(
       empty?: rows == [],
       impersonatable_user_ids:
         Accounts.impersonatable_user_ids(socket.assigns.current_scope.user, ids)
     )
     |> stream(:users, rows, reset: true)}
  end

  @impl true
  def handle_info({:livefilter, :updated, params}, socket) do
    {:noreply, push_patch(socket, to: ~p"/admin/users?#{params}")}
  end

  @impl true
  def handle_event("ask_impersonate", %{"user_id" => id, "email" => email}, socket)
      when is_binary(id) and is_binary(email) do
    {:noreply, assign(socket, :impersonating, %{user_id: id, email: email})}
  end

  def handle_event("cancel_impersonate", _params, socket) do
    {:noreply, assign(socket, :impersonating, nil)}
  end

  # The controller checks the start again: this only submits the form to it.
  def handle_event("impersonate", _params, %{assigns: %{impersonating: %{}}} = socket) do
    {:noreply, assign(socket, :trigger_impersonate, true)}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp filter_config do
    [
      LiveFilter.text(:email,
        label: "Email",
        operators: [:ilike],
        default_operator: :ilike,
        always_on: true
      )
    ]
  end

  defp offered_filters(filters) do
    Enum.flat_map(filters, fn filter ->
      cond do
        filter.operator in filter.config.operators -> [filter]
        filter.config.always_on -> [LiveFilter.Filter.new(filter.config)]
        true -> []
      end
    end)
  end

  # PostgreSQL text cannot hold U+0000, so no email can contain it.
  defp query(filters) do
    case Enum.find(filters, &(&1.field == :email)) do
      %{value: value} when is_binary(value) -> String.replace(value, <<0>>, "")
      _no_value -> ""
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="Users" active={:users}>
      <p class="text-sm text-muted">
        Everyone with a login. Impersonate a user to see and do what they can.
      </p>

      <div id="admin-users-filters" class="flex flex-wrap items-center gap-2">
        <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
      </div>

      <.table id="admin-users" rows={@streams.users}>
        <:col :let={{_id, row}} label="Email">
          <span class="font-medium">{row.user.email}</span>
        </:col>
        <:col :let={{_id, row}} label="Accounts">
          <span data-role="accounts" class="font-mono text-xs tabular-nums">{row.account_count}</span>
        </:col>
        <:col :let={{_id, row}} label="Status">
          <div class="flex flex-wrap gap-1">
            <.status_badge :if={row.user.superadmin} kind="primary">Superadmin</.status_badge>
            <.status_badge :if={is_nil(row.user.confirmed_at)}>Unconfirmed</.status_badge>
          </div>
        </:col>
        <:action :let={{_id, row}}>
          <.button
            :if={MapSet.member?(@impersonatable_user_ids, row.user.id)}
            id={"impersonate-#{row.user.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-eye-mini"
            phx-click={
              JS.push("ask_impersonate", value: %{user_id: row.user.id, email: row.user.email})
            }
            aria-label={"Impersonate #{row.user.email}"}
          >
            Impersonate
          </.button>
        </:action>
      </.table>

      <.empty_state :if={@empty?} id="admin-users-empty" icon="hero-users" title="No users match">
        Change or clear the email filter.
      </.empty_state>

      <.confirm_dialog
        :if={@impersonating}
        id="confirm-impersonate-user"
        title="Impersonate user"
        confirm_label="Impersonate"
        destructive={false}
        on_confirm={JS.push("impersonate")}
        on_cancel="cancel_impersonate"
      >
        Act as <strong>{@impersonating.email}</strong>
        for up to {Impersonation.duration_minutes()} minutes, in every account they belong to.
        Settings, API keys and the admin screens stay closed until you stop.
      </.confirm_dialog>

      <.form
        :if={@impersonating}
        for={%{}}
        id="impersonate-form"
        action={~p"/admin/users/#{@impersonating.user_id}/impersonation"}
        phx-trigger-action={@trigger_impersonate}
        class="hidden"
      >
      </.form>
    </Layouts.admin>
    """
  end
end
