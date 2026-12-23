defmodule GoodBaseWeb.AccountUsersLive do
  @moduledoc """
  The members of the current account.

  Needs `members:view`. Add User needs `members:invite`, Remove needs
  `members:remove`, Lock access needs `members:lock`, and Edit roles needs
  `members:assign_roles`. Impersonate
  shows on each member the viewer may impersonate
  (`GoodBase.Authorization.impersonatable_user_ids/2`) and, once confirmed,
  posts to `GoodBaseWeb.ImpersonationController`, which writes the session.
  Controls follow `current_scope`; the context functions check again on
  every action.

  The list has saved views (`GoodBase.Views`, page type
  `GoodBase.Views.Pages.Members`, through `GoodBaseWeb.ViewsHook`): its
  filters (a LiveFilter bar), columns and order live in the URL and can be
  saved as a personal view, or with `views:manage` as one for everyone in
  the account. It is the reference for adopting views on a list.
  """
  use GoodBaseWeb, :live_view

  import GoodBaseWeb.AccountUserRolesComponent, only: [edit_roles_form: 1]

  alias GoodBase.Accounts
  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Authorization.Role
  alias GoodBase.Views.Pages.Members
  alias GoodBaseWeb.AccountUserFormComponent
  alias GoodBaseWeb.LiveFilterParams
  alias GoodBaseWeb.Shared.MemberDisplayHelpers
  alias GoodBaseWeb.ViewsHook

  @column_labels %{
    "email" => "Email",
    "roles" => "Roles",
    "joined" => "Joined",
    "confirmed" => "Confirmed"
  }
  @filter_labels %{"email" => "Email", "role" => "Role", "status" => "Status"}

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "members:view"}}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       active_nav: :account_users,
       removing: nil,
       locking: nil,
       impersonating: nil,
       trigger_impersonate: false
     )
     |> ViewsHook.attach(Members,
       path: &users_path(&1.assigns.current_account),
       columns: @column_labels,
       filters: @filter_labels
     )}
  end

  @impl true
  def handle_params(params, _url, socket) do
    socket = load_page(socket)
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  @doc false
  # Called by `GoodBaseWeb.UserAuth` once `current_scope` was reloaded.
  def permissions_changed(socket) do
    socket |> load_page() |> revalidate_action()
  end

  # The view state, the filter bar and the members, in that order: the
  # state decides the filters, and the filters the members.
  defp load_page(socket) do
    socket = ViewsHook.load(socket)
    state = socket.assigns.saved_views.state
    roles = Authorization.list_roles(socket.assigns.current_scope)
    config = filter_config(roles)
    {parsed, _other} = LiveFilter.from_params(state.filters, config)
    filters = LiveFilterParams.offered_filters(parsed)

    socket
    |> assign(
      roles: roles,
      roles_by_id: Map.new(roles, &{&1.id, &1}),
      list_options: [{:sort, sort_option(state.sort)} | list_options(filters)]
    )
    |> LiveFilter.init(config, filters)
    |> load_members()
  end

  defp load_members(socket) do
    scope = socket.assigns.current_scope
    members = Accounts.list_account_members(scope.account.id, socket.assigns.list_options)
    impersonatable = Authorization.impersonatable_user_ids(scope, Enum.map(members, & &1.user_id))

    socket
    |> assign(:impersonatable_user_ids, impersonatable)
    |> assign(:user_count, length(members))
    |> assign(:filtered?, Enum.any?(socket.assigns.list_options, &(elem(&1, 0) != :sort)))
    |> stream(:account_users, members, reset: true)
  end

  ## Filters

  defp filter_config(roles) do
    [
      LiveFilter.text(:email,
        label: "Email",
        operators: [:ilike, :eq],
        default_operator: :ilike,
        mode: :command
      ),
      LiveFilter.select(:role,
        label: "Role",
        operators: [:eq],
        options: Enum.map(roles, &{&1.name, &1.id}),
        always_on: true
      ),
      LiveFilter.select(:status,
        label: "Status",
        operators: [:eq],
        options: [{"Active", "active"}, {"Locked", "locked"}],
        always_on: true
      )
    ]
  end

  defp list_options(filters) do
    for filter <- filters, {:ok, option} <- [list_option(filter)], do: option
  end

  # LiveFilter has already taken the `*` wildcards off an ilike value.
  defp list_option(%{field: :email, operator: :ilike, value: value}),
    do: text_option(:contains, value)

  defp list_option(%{field: :email, operator: :eq, value: value}), do: text_option(:eq, value)

  defp list_option(%{field: :role, operator: :eq, value: <<_::binary-size(36)>> = id}) do
    with {:ok, role_id} <- Ecto.UUID.cast(id), do: {:ok, {:role_id, role_id}}
  end

  defp list_option(%{field: :status, operator: :eq, value: "active"}),
    do: {:ok, {:status, :active}}

  defp list_option(%{field: :status, operator: :eq, value: "locked"}),
    do: {:ok, {:status, :locked}}

  defp list_option(_filter), do: :error

  # PostgreSQL text cannot hold U+0000, so no email can match such a value.
  defp text_option(match, value) when is_binary(value) and value != "" do
    if String.contains?(value, <<0>>), do: :error, else: {:ok, {:email, {match, value}}}
  end

  defp text_option(_match, _value), do: :error

  defp sort_option(sort) do
    [field, direction] = String.split(sort, ".")
    {String.to_existing_atom(field), String.to_existing_atom(direction)}
  end

  defp apply_action(socket, :index, _params) do
    assign(socket, page_title: "Users", breadcrumbs: [%{label: "Users"}], editing: nil)
  end

  defp apply_action(socket, :new, _params) do
    path = list_path(socket.assigns)

    if Authorization.can?(socket.assigns.current_scope, "members:invite") do
      assign(socket,
        page_title: "Add User",
        editing: nil,
        breadcrumbs: [%{label: "Users", to: path}, %{label: "Add User"}]
      )
    else
      deny(socket)
    end
  end

  defp apply_action(socket, :edit_roles, %{"id" => id}) do
    path = list_path(socket.assigns)

    with {:ok, member} <- Accounts.get_account_member(socket.assigns.current_account.id, id),
         true <- can_edit_roles?(socket.assigns.current_scope, member, socket.assigns.roles_by_id) do
      assign(socket,
        page_title: "Edit roles",
        editing: member,
        breadcrumbs: [%{label: "Users", to: path}, %{label: "Edit roles"}]
      )
    else
      _ -> deny(socket)
    end
  end

  # A permission change may have taken away the form that is open.
  defp revalidate_action(%{assigns: %{live_action: :index}} = socket), do: socket

  defp revalidate_action(%{assigns: %{live_action: :new}} = socket),
    do: apply_action(socket, :new, %{})

  defp revalidate_action(%{assigns: %{live_action: :edit_roles, editing: %{id: id}}} = socket),
    do: apply_action(socket, :edit_roles, %{"id" => id})

  defp revalidate_action(socket), do: socket

  defp deny(socket) do
    socket
    |> put_flash(:error, MemberDisplayHelpers.error_message(:unauthorized))
    |> push_patch(to: list_path(socket.assigns))
  end

  @impl true
  def handle_event("ask_remove", %{"id" => id, "email" => email}, socket)
      when is_binary(id) and is_binary(email) do
    {:noreply, assign(socket, :removing, %{id: id, email: email})}
  end

  def handle_event("cancel_remove", _params, socket) do
    {:noreply, assign(socket, :removing, nil)}
  end

  def handle_event("ask_lock", %{"id" => id}, socket) when is_binary(id) do
    %{current_scope: scope, roles_by_id: roles} = socket.assigns

    with {:ok, member} <- Accounts.get_account_member(scope.account.id, id),
         true <- can_change_lock?(scope, member, roles),
         nil <- member.locked_at do
      {:noreply, assign(socket, :locking, member)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("cancel_lock", _params, socket) do
    {:noreply, assign(socket, :locking, nil)}
  end

  def handle_event(event, %{"id" => id}, socket)
      when event in ["lock_access", "unlock_access"] and is_binary(id) do
    scope = socket.assigns.current_scope
    socket = assign(socket, :locking, nil)

    {result, message} =
      case event do
        "lock_access" -> {Accounts.lock_account_member(scope, id), "User access locked."}
        "unlock_access" -> {Accounts.unlock_account_member(scope, id), "User access unlocked."}
      end

    case result do
      {:ok, _member} ->
        {:noreply, socket |> load_members() |> put_flash(:info, message)}

      {:error, :self} ->
        {:noreply, put_flash(socket, :error, "You cannot lock your own access.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, MemberDisplayHelpers.error_message(reason))}
    end
  end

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

  def handle_event("delete", %{"id" => id}, socket) when is_binary(id) do
    scope = socket.assigns.current_scope
    socket = assign(socket, :removing, nil)

    case Accounts.delete_account_member(scope, id) do
      :ok ->
        {:noreply, socket |> load_members() |> put_flash(:info, "User removed from account.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, MemberDisplayHelpers.error_message(reason))}
    end
  end

  def handle_event("save_roles", %{"member_id" => id} = params, socket) when is_binary(id) do
    role_ids = role_ids(params)

    case Authorization.set_member_roles(socket.assigns.current_scope, id, role_ids) do
      {:ok, _member} ->
        {:noreply,
         socket
         |> put_flash(:info, "Roles updated.")
         |> push_patch(to: list_path(socket.assigns))}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, MemberDisplayHelpers.error_message(reason))
         |> push_patch(to: list_path(socket.assigns))}
    end
  end

  # Forged or malformed events end here.
  def handle_event(event, _params, socket)
      when event in ["delete", "save_roles", "lock_access", "unlock_access"],
      do: {:noreply, put_flash(socket, :error, MemberDisplayHelpers.error_message(:not_found))}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # Only strings: a forged event can send anything.
  defp role_ids(%{"role_ids" => ids}) when is_list(ids),
    do: ids |> Enum.filter(&is_binary/1) |> Enum.reject(&(&1 == ""))

  defp role_ids(_params), do: []

  # The row controls only mirror what the context functions enforce.
  defp can_remove?(scope, member, roles_by_id) do
    Authorization.can?(scope, "members:remove") and member.user_id != scope.user.id and
      covers_all?(scope, member, roles_by_id)
  end

  defp can_change_lock?(scope, member, roles_by_id) do
    Authorization.can?(scope, "members:lock") and not Scope.impersonating?(scope) and
      member.user_id != scope.user.id and not Enum.any?(member.roles, &Role.owner?/1) and
      covers_all?(scope, member, roles_by_id)
  end

  defp show_locked_badge?(member, column, [first | _]),
    do: not is_nil(member.locked_at) and column == first

  defp show_locked_badge?(_member, _column, _columns), do: false

  defp can_edit_roles?(scope, member, roles_by_id) do
    Authorization.can?(scope, "members:assign_roles") and
      (scope.owner? or not Enum.any?(member.roles, &(&1.template_key == "owner"))) and
      Enum.all?(member.roles, &Map.has_key?(roles_by_id, &1.id))
  end

  defp covers_all?(scope, member, roles_by_id) do
    Enum.all?(member.roles, fn role ->
      case Map.fetch(roles_by_id, role.id) do
        {:ok, full} -> Authorization.covers_role?(scope, full)
        :error -> false
      end
    end)
  end

  defp column_label(column), do: Map.get(@column_labels, column, column)

  defp users_path(account), do: ~p"/dashboard/accounts/#{account.slug}/users"

  # The list as it is shown, to come back to from a dialog.
  defp list_path(assigns), do: ViewsHook.url(assigns.saved_views)

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(
        users_path: users_path(assigns.current_account),
        list_path: list_path(assigns),
        query: query(assigns.saved_views.state.params),
        can_invite?: Authorization.can?(assigns.current_scope, "members:invite"),
        can_remove_others?: Authorization.can?(assigns.current_scope, "members:remove")
      )

    ~H"""
    <div id="account-users-page" class="space-y-6">
      <.header icon="hero-users">
        Users
        <:subtitle>
          <span id="account-users-count">
            <%= if @filtered? do %>
              {@user_count} matching {if @user_count == 1, do: "user", else: "users"}.
            <% else %>
              {@user_count} {if @user_count == 1, do: "user", else: "users"} in this account.
            <% end %>
          </span>
        </:subtitle>
        <:actions>
          <.button
            :if={@can_invite?}
            id="add-account-user"
            patch={"#{@users_path}/new#{@query}"}
            variant="primary"
            size="sm"
            icon="hero-plus-mini"
          >
            Add user
          </.button>
        </:actions>
      </.header>

      <ViewsHook.bar id="members" views={@saved_views} />

      <div id="account-users-filters" class="flex flex-wrap items-center gap-2">
        <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
      </div>

      <.table id="account-users" rows={@streams.account_users}>
        <:col
          :let={{_id, member}}
          :for={column <- @saved_views.state.columns}
          label={column_label(column)}
          sort={ViewsHook.sort(@saved_views, column)}
        >
          <div
            :if={show_locked_badge?(member, column, @saved_views.state.columns)}
            class="inline-flex flex-wrap items-center justify-end gap-2 md:justify-start"
          >
            <.member_cell column={column} member={member} />
            <.status_badge id={"member-locked-#{member.id}"} kind="error">
              Locked
            </.status_badge>
          </div>
          <.member_cell
            :if={not show_locked_badge?(member, column, @saved_views.state.columns)}
            column={column}
            member={member}
          />
        </:col>
        <:action :let={{_id, member}}>
          <.member_actions
            member={member}
            current_scope={@current_scope}
            roles_by_id={@roles_by_id}
            impersonatable_user_ids={@impersonatable_user_ids}
            can_remove_others?={@can_remove_others?}
            users_path={@users_path}
            query={@query}
          />
        </:action>
      </.table>
    </div>

    <.confirm_dialog
      :if={@removing}
      id="confirm-remove-user"
      title="Remove user"
      confirm_label="Remove user"
      on_confirm={JS.push("delete", value: %{id: @removing.id})}
      on_cancel="cancel_remove"
    >
      <strong>{@removing.email}</strong> loses access to this account at once.
    </.confirm_dialog>

    <.confirm_dialog
      :if={@locking}
      id="confirm-lock-access"
      title="Lock access"
      confirm_label="Lock access"
      on_confirm={JS.push("lock_access", value: %{id: @locking.id})}
      on_cancel="cancel_lock"
    >
      <strong>{@locking.user.email}</strong> loses access to this account until you unlock it.
      Their MCP clients must reconnect afterward.
    </.confirm_dialog>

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
      for up to {GoodBase.Accounts.Impersonation.duration_minutes()} minutes. You see and do what
      they can in this account until you stop.
    </.confirm_dialog>

    <.form
      :if={@impersonating}
      for={%{}}
      id="impersonate-form"
      action={~p"/dashboard/accounts/#{@current_account.slug}/impersonation"}
      phx-trigger-action={@trigger_impersonate}
      class="hidden"
    >
      <input type="hidden" name="user_id" value={@impersonating.user_id} />
    </.form>

    <ViewsHook.dialogs views={@saved_views} />

    <.editor_dialog
      :if={@live_action == :new and @can_invite?}
      id="account-user-modal"
      title={@page_title}
      on_cancel={JS.patch(@list_path)}
    >
      <.live_component
        module={AccountUserFormComponent}
        id="account-user-form-component"
        current_account={@current_account}
        current_scope={@current_scope}
        roles={@roles}
        patch={@list_path}
      />
    </.editor_dialog>

    <.editor_dialog
      :if={@live_action == :edit_roles and @editing}
      id="account-user-roles-modal"
      title="Edit roles"
      on_cancel={JS.patch(@list_path)}
    >
      <.edit_roles_form member={@editing} roles={@roles} scope={@current_scope} patch={@list_path} />
    </.editor_dialog>
    """
  end

  attr :member, :map, required: true
  attr :current_scope, :map, required: true
  attr :roles_by_id, :map, required: true
  attr :impersonatable_user_ids, :any, required: true
  attr :can_remove_others?, :boolean, required: true
  attr :users_path, :string, required: true
  attr :query, :string, required: true

  defp member_actions(assigns) do
    can_edit_roles? = can_edit_roles?(assigns.current_scope, assigns.member, assigns.roles_by_id)
    can_impersonate? = MapSet.member?(assigns.impersonatable_user_ids, assigns.member.user_id)

    can_change_lock? =
      can_change_lock?(assigns.current_scope, assigns.member, assigns.roles_by_id)

    can_remove? = can_remove?(assigns.current_scope, assigns.member, assigns.roles_by_id)

    remove_self? =
      assigns.can_remove_others? and assigns.member.user_id == assigns.current_scope.user.id

    has_primary? = can_edit_roles? or can_impersonate?
    has_access? = can_change_lock? or can_remove? or remove_self?

    assigns =
      assign(assigns,
        can_edit_roles?: can_edit_roles?,
        can_impersonate?: can_impersonate?,
        can_change_lock?: can_change_lock?,
        can_remove?: can_remove?,
        remove_self?: remove_self?,
        has_separator?: has_primary? and has_access?,
        has_any?: has_primary? or has_access?
      )

    ~H"""
    <.menu
      :if={@has_any?}
      id={"member-actions-#{@member.id}"}
      label={"Actions for #{@member.user.email}"}
      position="end"
      trigger_class="ui-button ui-button-ghost ui-button-sm"
      panel_class="w-48"
    >
      <:trigger>
        <.icon name="hero-ellipsis-horizontal" class="size-4" />
      </:trigger>
      <li :if={@can_edit_roles?}>
        <.link
          id={"edit-roles-#{@member.id}"}
          patch={"#{@users_path}/#{@member.id}/roles#{@query}"}
          class="menu-item"
          aria-label={"Edit roles of #{@member.user.email}"}
        >
          <.icon name="hero-pencil-square-mini" class="size-4 text-muted" /> Edit roles
        </.link>
      </li>
      <li :if={@can_impersonate?}>
        <button
          id={"impersonate-#{@member.id}"}
          type="button"
          class="menu-item"
          phx-click={
            JS.push("ask_impersonate",
              value: %{user_id: @member.user_id, email: @member.user.email}
            )
          }
          aria-label={"Impersonate #{@member.user.email}"}
        >
          <.icon name="hero-eye-mini" class="size-4 text-muted" /> Impersonate
        </button>
      </li>
      <.menu_separator :if={@has_separator?} />
      <li :if={@can_change_lock?}>
        <button
          id={"member-access-#{@member.id}"}
          type="button"
          class="menu-item"
          phx-click={
            JS.push(if(@member.locked_at, do: "unlock_access", else: "ask_lock"),
              value: %{id: @member.id}
            )
          }
          aria-label={"#{if @member.locked_at, do: "Unlock", else: "Lock"} access for #{@member.user.email}"}
        >
          <.icon
            name={if @member.locked_at, do: "hero-lock-open-mini", else: "hero-lock-closed-mini"}
            class="size-4 text-muted"
          />
          {if @member.locked_at, do: "Unlock access", else: "Lock access"}
        </button>
      </li>
      <li :if={@can_remove?}>
        <button
          id={"remove-#{@member.id}"}
          type="button"
          class="menu-item"
          phx-click={JS.push("ask_remove", value: %{id: @member.id, email: @member.user.email})}
          aria-label={"Remove #{@member.user.email}"}
        >
          <.icon name="hero-trash-mini" class="size-4 text-muted" /> Remove
        </button>
      </li>
      <%!-- Focusable so the reason is reachable; it sends no event. --%>
      <li :if={@remove_self?}>
        <button
          id={"remove-self-#{@member.id}"}
          type="button"
          class="menu-item"
          aria-disabled="true"
          aria-describedby="remove-self-reason"
          title="You can't remove yourself from this account."
        >
          <.icon name="hero-trash-mini" class="size-4 text-muted" /> Remove
        </button>
        <span id="remove-self-reason" class="sr-only">
          You can't remove yourself from this account.
        </span>
      </li>
    </.menu>
    """
  end

  attr :column, :string, required: true
  attr :member, :map, required: true

  defp member_cell(%{column: "email"} = assigns) do
    ~H"""
    <span class="font-medium">{@member.user.email}</span>
    """
  end

  defp member_cell(%{column: "roles"} = assigns) do
    ~H"""
    <div class="flex flex-wrap gap-1">
      <.status_badge :for={role <- @member.roles} id={"member-role-#{@member.id}-#{role.id}"}>
        {role.name}
      </.status_badge>
    </div>
    """
  end

  defp member_cell(%{column: "joined"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{MemberDisplayHelpers.format_date(@member.inserted_at)}</span>
    """
  end

  defp member_cell(%{column: "confirmed"} = assigns) do
    ~H"""
    <span :if={@member.user.confirmed_at} class="font-mono text-xs">
      {MemberDisplayHelpers.format_date(@member.user.confirmed_at)}
    </span>
    <.status_badge :if={is_nil(@member.user.confirmed_at)}>Unconfirmed</.status_badge>
    """
  end

  defp query(params) when params == %{}, do: ""
  defp query(params), do: "?" <> URI.encode_query(params)
end
