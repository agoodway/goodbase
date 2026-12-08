defmodule GoodBaseWeb.AccountUsersLive do
  @moduledoc """
  The members of the current account.

  Needs `members:view`. Add User needs `members:invite`, Remove needs
  `members:remove` and Edit roles needs `members:assign_roles`. Controls
  follow `current_scope`; the context functions check again on every action.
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
    {:ok, assign(socket, :active_nav, :account_users)}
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

    socket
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
  def handle_event("delete", %{"id" => id}, socket) when is_binary(id) do
    scope = socket.assigns.current_scope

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
        can_invite?: Authorization.can?(assigns.current_scope, "members:invite")
      )

    ~H"""
    <div id="account-users-page" class="space-y-6">
      <div class="flex items-end justify-between">
        <div>
          <h1 class="text-xl font-bold tracking-tight text-base-content">Users</h1>
          <p id="account-users-count" class="mt-0.5 text-sm text-base-content/50">
            {@user_count} {if @user_count == 1, do: "user", else: "users"} in this account.
          </p>
        </div>
        <.button :if={@can_invite?} id="add-account-user" patch={"#{@users_path}/new"}>
          <.icon name="hero-plus-mini" class="size-4" /> Add User
        </.button>
      </div>

      <div class="overflow-x-auto rounded-xl border border-base-300/60 bg-base-100">
        <.table id="account-users" rows={@streams.account_users}>
          <:col :let={{_id, member}} label="Email">
            <span class="font-medium">{member.user.email}</span>
          </:col>
          <:col :let={{_id, member}} label="Roles">
            <div class="flex flex-wrap gap-1">
              <span
                :for={role <- member.roles}
                id={"member-role-#{member.id}-#{role.id}"}
                class="badge badge-sm badge-ghost"
              >
                {role.name}
              </span>
            </div>
          </:col>
          <:col :let={{_id, member}} label="Joined">
            <span class="text-xs">{MemberDisplayHelpers.format_date(member.inserted_at)}</span>
          </:col>
          <:action :let={{_id, member}}>
            <.link
              :if={can_edit_roles?(@current_scope, member, @roles_by_id)}
              id={"edit-roles-#{member.id}"}
              patch={"#{@users_path}/#{member.id}/roles"}
              class="inline-flex items-center gap-1.5 text-sm text-base-content/60 transition-colors hover:text-primary"
            >
              <.icon name="hero-pencil-square-mini" class="size-3.5" /> Edit roles
            </.link>
          </:action>
          <:action :let={{_id, member}}>
            <.link
              :if={can_remove?(@current_scope, member, @roles_by_id)}
              id={"remove-#{member.id}"}
              phx-click="delete"
              phx-value-id={member.id}
              data-confirm="Are you sure you want to remove this user from the account?"
              class="inline-flex items-center gap-1.5 text-sm text-base-content/60 transition-colors hover:text-error"
            >
              <.icon name="hero-trash-mini" class="size-3.5" /> Remove
            </.link>
          </:action>
        </.table>
      </div>
    </div>

    <div
      :if={@live_action == :new and @can_invite?}
      id="account-user-modal"
      class="modal modal-open"
      role="dialog"
      aria-modal="true"
      aria-labelledby="account-user-modal-title"
      phx-window-keydown={JS.patch(@users_path)}
      phx-key="escape"
    >
      <div class="modal-box max-w-md rounded-xl border border-base-300/60 bg-base-100 p-0 shadow-xl">
        <.live_component
          module={AccountUserFormComponent}
          id="account-user-form-component"
          title={@page_title}
          account={@current_account}
          scope={@current_scope}
          roles={@roles}
          patch={@users_path}
        />
      </div>
      <.link patch={@users_path} class="modal-backdrop" aria-label="close">close</.link>
    </div>

    <div
      :if={@live_action == :edit_roles and @editing}
      id="account-user-roles-modal"
      class="modal modal-open"
      role="dialog"
      aria-modal="true"
      aria-labelledby="account-user-roles-modal-title"
      phx-window-keydown={JS.patch(@users_path)}
      phx-key="escape"
    >
      <div class="modal-box max-w-md rounded-xl border border-base-300/60 bg-base-100 p-0 shadow-xl">
        <.edit_roles_form member={@editing} roles={@roles} scope={@current_scope} patch={@users_path} />
      </div>
      <.link patch={@users_path} class="modal-backdrop" aria-label="close">close</.link>
    </div>
    """
  end
end
