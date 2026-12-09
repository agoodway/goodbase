defmodule GoodBaseWeb.AccountUsersLive do
  @moduledoc """
  The members of the current account.

  Needs `members:view`. Add User needs `members:invite`, Remove needs
  `members:remove` and Edit roles needs `members:assign_roles`. Impersonate
  shows on each member the viewer may impersonate
  (`GoodBase.Authorization.impersonatable_user_ids/2`) and, once confirmed,
  posts to `GoodBaseWeb.ImpersonationController`, which writes the session.
  Controls follow `current_scope`; the context functions check again on
  every action.
  """
  use GoodBaseWeb, :live_view

  import GoodBaseWeb.AccountUserRolesComponent, only: [edit_roles_form: 1]

  alias GoodBase.Accounts
  alias GoodBase.Authorization
  alias GoodBaseWeb.AccountUserFormComponent
  alias GoodBaseWeb.Shared.MemberDisplayHelpers

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "members:view"}}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       active_nav: :account_users,
       removing: nil,
       impersonating: nil,
       trigger_impersonate: false
     )}
  end

  @impl true
  def handle_params(params, _url, socket) do
    socket = load_members(socket)
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  @doc false
  # Called by `GoodBaseWeb.UserAuth` once `current_scope` was reloaded.
  def permissions_changed(socket) do
    socket |> load_members() |> revalidate_action()
  end

  defp load_members(socket) do
    scope = socket.assigns.current_scope
    members = Accounts.list_account_members(scope.account.id)
    roles = Authorization.list_roles(scope)
    impersonatable = Authorization.impersonatable_user_ids(scope, Enum.map(members, & &1.user_id))

    socket
    |> assign(:impersonatable_user_ids, impersonatable)
    |> assign(:user_count, length(members))
    |> assign(:roles, roles)
    |> assign(:roles_by_id, Map.new(roles, &{&1.id, &1}))
    |> stream(:account_users, members, reset: true)
  end

  defp apply_action(socket, :index, _params) do
    assign(socket, page_title: "Users", breadcrumbs: [%{label: "Users"}], editing: nil)
  end

  defp apply_action(socket, :new, _params) do
    path = users_path(socket.assigns.current_account)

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
    path = users_path(socket.assigns.current_account)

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
    |> push_patch(to: users_path(socket.assigns.current_account))
  end

  @impl true
  def handle_event("ask_remove", %{"id" => id, "email" => email}, socket)
      when is_binary(id) and is_binary(email) do
    {:noreply, assign(socket, :removing, %{id: id, email: email})}
  end

  def handle_event("cancel_remove", _params, socket) do
    {:noreply, assign(socket, :removing, nil)}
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
         |> push_patch(to: users_path(socket.assigns.current_account))}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, MemberDisplayHelpers.error_message(reason))
         |> push_patch(to: users_path(socket.assigns.current_account))}
    end
  end

  # Forged or malformed events end here.
  def handle_event(event, _params, socket) when event in ["delete", "save_roles"],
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

  defp users_path(account), do: ~p"/dashboard/accounts/#{account.slug}/users"

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        users_path: users_path(assigns.current_account),
        can_invite?: Authorization.can?(assigns.current_scope, "members:invite"),
        can_remove_others?: Authorization.can?(assigns.current_scope, "members:remove")
      )

    ~H"""
    <div id="account-users-page" class="space-y-6">
      <.header icon="hero-users">
        Users
        <:subtitle>
          <span id="account-users-count">
            {@user_count} {if @user_count == 1, do: "user", else: "users"} in this account.
          </span>
        </:subtitle>
        <:actions>
          <.button
            :if={@can_invite?}
            id="add-account-user"
            patch={"#{@users_path}/new"}
            variant="primary"
            size="sm"
            icon="hero-plus-mini"
          >
            Add user
          </.button>
        </:actions>
      </.header>

      <.table id="account-users" rows={@streams.account_users}>
        <:col :let={{_id, member}} label="Email">
          <span class="font-medium">{member.user.email}</span>
        </:col>
        <:col :let={{_id, member}} label="Roles">
          <div class="flex flex-wrap gap-1">
            <.status_badge :for={role <- member.roles} id={"member-role-#{member.id}-#{role.id}"}>
              {role.name}
            </.status_badge>
          </div>
        </:col>
        <:col :let={{_id, member}} label="Joined">
          <span class="font-mono text-xs">
            {MemberDisplayHelpers.format_date(member.inserted_at)}
          </span>
        </:col>
        <:action :let={{_id, member}}>
          <.button
            :if={can_edit_roles?(@current_scope, member, @roles_by_id)}
            id={"edit-roles-#{member.id}"}
            patch={"#{@users_path}/#{member.id}/roles"}
            variant="ghost"
            size="sm"
            icon="hero-pencil-square-mini"
            aria-label={"Edit roles of #{member.user.email}"}
          >
            Edit roles
          </.button>
        </:action>
        <:action :let={{_id, member}}>
          <.button
            :if={MapSet.member?(@impersonatable_user_ids, member.user_id)}
            id={"impersonate-#{member.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-eye-mini"
            phx-click={
              JS.push("ask_impersonate", value: %{user_id: member.user_id, email: member.user.email})
            }
            aria-label={"Impersonate #{member.user.email}"}
          >
            Impersonate
          </.button>
        </:action>
        <:action :let={{_id, member}}>
          <.button
            :if={can_remove?(@current_scope, member, @roles_by_id)}
            id={"remove-#{member.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-trash-mini"
            phx-click={JS.push("ask_remove", value: %{id: member.id, email: member.user.email})}
            aria-label={"Remove #{member.user.email}"}
          >
            Remove
          </.button>
          <%!-- Focusable so the reason is reachable; it sends no event. --%>
          <.button
            :if={@can_remove_others? and member.user_id == @current_scope.user.id}
            id={"remove-self-#{member.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-trash-mini"
            aria-disabled="true"
            aria-describedby="remove-self-reason"
            title="You can't remove yourself from this account."
          >
            Remove
          </.button>
          <span
            :if={@can_remove_others? and member.user_id == @current_scope.user.id}
            id="remove-self-reason"
            class="sr-only"
          >
            You can't remove yourself from this account.
          </span>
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

    <.editor_dialog
      :if={@live_action == :new and @can_invite?}
      id="account-user-modal"
      title={@page_title}
      on_cancel={JS.patch(@users_path)}
    >
      <.live_component
        module={AccountUserFormComponent}
        id="account-user-form-component"
        account={@current_account}
        scope={@current_scope}
        roles={@roles}
        patch={@users_path}
      />
    </.editor_dialog>

    <.editor_dialog
      :if={@live_action == :edit_roles and @editing}
      id="account-user-roles-modal"
      title="Edit roles"
      on_cancel={JS.patch(@users_path)}
    >
      <.edit_roles_form member={@editing} roles={@roles} scope={@current_scope} patch={@users_path} />
    </.editor_dialog>
    """
  end
end
