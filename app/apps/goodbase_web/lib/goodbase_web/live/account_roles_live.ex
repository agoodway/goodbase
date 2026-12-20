defmodule GoodBaseWeb.AccountRolesLive do
  @moduledoc """
  The roles of the current account.

  Needs `roles:view`. New, Edit and Delete need `roles:manage`. Controls
  follow `current_scope`; the context functions check again on every action.
  """
  use GoodBaseWeb, :live_view

  import GoodBaseWeb.AccountRoleFormComponent, only: [role_form: 1]

  alias GoodBase.Authorization
  alias GoodBase.Authorization.Role

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "roles:view"}}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, active_nav: :account_roles, deleting: nil)}
  end

  @impl true
  def handle_params(params, _url, socket) do
    socket = load_roles(socket)
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  @doc false
  # Called by `GoodBaseWeb.UserAuth` once `current_scope` was reloaded.
  @spec permissions_changed(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def permissions_changed(socket) do
    allowed = Authorization.allowed_permissions(socket.assigns.current_scope)

    socket
    |> assign(:selected, Enum.filter(socket.assigns.selected, &MapSet.member?(allowed, &1)))
    |> load_roles()
    |> revalidate_action()
  end

  defp load_roles(socket) do
    assign(socket, :roles, Authorization.list_roles(socket.assigns.current_scope))
  end

  defp apply_action(socket, :index, _params), do: assign_index(socket)

  defp apply_action(socket, :new, _params) do
    if manage?(socket) do
      role = %Role{role_permissions: []}

      socket
      |> assign_form(role, role, %{}, [])
      |> assign(page_title: "New Role", breadcrumbs: crumbs(socket, "New Role"))
    else
      deny(socket, :unauthorized)
    end
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    scope = socket.assigns.current_scope

    with true <- manage?(socket) or {:error, :unauthorized},
         {:ok, role} <- Authorization.get_role(scope, id),
         false <- Role.owner?(role) and {:error, :locked},
         true <- Authorization.covers_role?(scope, role) or {:error, :unauthorized} do
      socket
      |> assign_form(role, role, %{}, selected_names(scope, role))
      |> assign(page_title: "Edit Role", breadcrumbs: crumbs(socket, "Edit Role"))
    else
      {:error, reason} -> deny(socket, reason)
    end
  end

  # A permission change may have taken away the form that is open.
  # The open form keeps its `editing` role, so the version it submits stays
  # the one it opened with.
  defp revalidate_action(%{assigns: %{live_action: :new}} = socket) do
    if manage?(socket), do: socket, else: deny(socket, :unauthorized)
  end

  defp revalidate_action(%{assigns: %{live_action: :edit, editing: %{id: id}}} = socket) do
    scope = socket.assigns.current_scope

    with true <- manage?(socket) or {:error, :unauthorized},
         {:ok, role} <- Authorization.get_role(scope, id),
         true <- Authorization.covers_role?(scope, role) or {:error, :unauthorized} do
      socket
    else
      {:error, reason} -> deny(socket, reason)
    end
  end

  defp revalidate_action(socket), do: socket

  defp assign_index(socket) do
    assign(socket,
      page_title: "Roles",
      breadcrumbs: [%{label: "Roles"}],
      editing: nil,
      form: nil,
      selected: []
    )
  end

  defp crumbs(socket, label),
    do: [%{label: "Roles", to: roles_path(socket.assigns.current_account)}, %{label: label}]

  defp assign_form(socket, role, editing, params, selected) do
    changeset = Authorization.change_role(role, params)

    assign(socket,
      editing: if(editing.id, do: editing),
      form: to_form(changeset, as: :role),
      selected: selected
    )
  end

  defp selected_names(scope, role) do
    allowed = Authorization.allowed_permissions(scope)
    role |> Role.permission_names() |> Enum.filter(&MapSet.member?(allowed, &1))
  end

  defp deny(socket, reason) do
    socket
    |> put_flash(:error, error_message(reason))
    |> push_patch(to: roles_path(socket.assigns.current_account))
  end

  @impl true
  def handle_event("validate", %{"role" => params}, socket) when is_map(params) do
    case socket.assigns do
      %{form: %Phoenix.HTML.Form{}, live_action: action} when action in [:new, :edit] ->
        params = normalize(params)
        base = socket.assigns.editing || %Role{role_permissions: []}

        changeset =
          base |> Authorization.change_role(params) |> Map.put(:action, :validate)

        {:noreply,
         assign(socket,
           form: to_form(changeset, as: :role),
           selected: Map.get(params, "permissions", [])
         )}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("save", params, socket) do
    scope = socket.assigns.current_scope
    role_params = role_params(params)
    target_id = target_id(params, socket)

    result =
      cond do
        is_nil(role_params) -> {:error, :not_found}
        target_id -> update_role(scope, target_id, role_params)
        socket.assigns.live_action == :new -> Authorization.create_role(scope, role_params)
        true -> {:error, :not_found}
      end

    case {result, target_id} do
      {{:ok, _role}, nil} -> {:noreply, saved(socket, "Role created.")}
      {{:ok, _role}, _id} -> {:noreply, saved(socket, "Role updated.")}
      {{:error, %Ecto.Changeset{} = changeset}, _} -> {:noreply, show_errors(socket, changeset)}
      {{:error, reason}, _} -> {:noreply, flash_back(socket, reason)}
    end
  end

  def handle_event("ask_delete", %{"id" => id}, socket) when is_binary(id) do
    {:noreply, assign(socket, :deleting, Enum.find(socket.assigns.roles, &(&1.id == id)))}
  end

  def handle_event("cancel_delete", _params, socket) do
    {:noreply, assign(socket, :deleting, nil)}
  end

  def handle_event("delete", %{"id" => id}, socket) when is_binary(id) do
    socket = assign(socket, :deleting, nil)

    case Authorization.delete_role(socket.assigns.current_scope, id) do
      {:ok, _role} ->
        {:noreply, socket |> load_roles() |> put_flash(:info, "Role deleted.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  # Forged or malformed events end here.
  def handle_event("delete", _params, socket),
    do: {:noreply, put_flash(socket, :error, error_message(:not_found))}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp update_role(scope, id, role_params) do
    {version, role_params} = Map.pop(role_params, "lock_version")
    Authorization.update_role(scope, id, role_params, lock_version: parse_version(version))
  end

  # A missing or unreadable version can never match, so it reads as stale.
  defp parse_version(version) when is_binary(version) do
    case Integer.parse(version) do
      {int, ""} -> int
      _ -> -1
    end
  end

  defp parse_version(_version), do: -1

  defp role_params(%{"role" => %{} = params}), do: normalize(params)
  defp role_params(_params), do: nil

  # An unticked checklist submits no `permissions` key at all.
  defp normalize(params) do
    permissions =
      case params do
        %{"permissions" => list} when is_list(list) -> Enum.filter(list, &is_binary/1)
        _ -> []
      end

    Map.put(params, "permissions", permissions)
  end

  defp target_id(%{"id" => id}, _socket) when is_binary(id), do: id
  defp target_id(%{"id" => _}, _socket), do: "invalid"
  defp target_id(_params, %{assigns: %{live_action: :edit, editing: %{id: id}}}), do: id
  defp target_id(_params, _socket), do: nil

  defp saved(socket, message) do
    socket
    |> load_roles()
    |> put_flash(:info, message)
    |> push_patch(to: roles_path(socket.assigns.current_account))
  end

  defp show_errors(socket, changeset) do
    params = Map.new(changeset.params || %{})

    assign(socket,
      form: to_form(Map.put(changeset, :action, :validate), as: :role),
      selected: Map.get(params, "permissions", socket.assigns.selected)
    )
  end

  defp flash_back(socket, reason) do
    socket
    |> put_flash(:error, error_message(reason))
    |> push_patch(to: roles_path(socket.assigns.current_account))
  end

  defp error_message(:unauthorized), do: "You are not authorized to do that."
  defp error_message(:not_found), do: "Role not found."
  defp error_message(:locked), do: "The Owner role cannot be changed."
  defp error_message(:in_use), do: "This role is still assigned to users."

  defp error_message(:stale),
    do: "This role changed while you were editing. Reopen it and try again."

  defp manage?(socket), do: Authorization.can?(socket.assigns.current_scope, "roles:manage")

  defp roles_path(account), do: ~p"/dashboard/accounts/#{account.slug}/roles"

  defp permission_count(scope, role), do: length(selected_names(scope, role))

  defp manageable?(scope, role) do
    Authorization.can?(scope, "roles:manage") and not Role.owner?(role) and
      Authorization.covers_role?(scope, role)
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        roles_path: roles_path(assigns.current_account),
        can_manage?: Authorization.can?(assigns.current_scope, "roles:manage")
      )

    ~H"""
    <div id="account-roles-page" class="space-y-6">
      <.header icon="hero-shield-check">
        Roles
        <:subtitle>What each role lets people do in this account.</:subtitle>
        <:actions>
          <.button
            :if={@can_manage?}
            id="new-account-role"
            patch={"#{@roles_path}/new"}
            variant="primary"
            size="sm"
            icon="hero-plus-mini"
          >
            New role
          </.button>
        </:actions>
      </.header>

      <.table id="account-roles" rows={@roles} row_id={&"roles-#{&1.id}"}>
        <:col :let={role} label="Name">
          <span class="inline-flex items-center gap-1.5 font-medium">
            {role.name}
            <span :if={Role.owner?(role)} id={"role-locked-#{role.id}"} title="Locked">
              <.icon name="hero-lock-closed-mini" class="size-3.5 text-muted" />
              <span class="sr-only">Locked</span>
            </span>
          </span>
        </:col>
        <:col :let={role} label="Description">
          <span class="text-muted">{role.description}</span>
        </:col>
        <:col :let={role} label="Users"><span class="font-mono">{role.member_count}</span></:col>
        <:col :let={role} label="Permissions">
          <span class="font-mono">
            {if Role.owner?(role), do: "All", else: permission_count(@current_scope, role)}
          </span>
        </:col>
        <:action :let={role}>
          <.button
            :if={manageable?(@current_scope, role)}
            id={"edit-role-#{role.id}"}
            patch={"#{@roles_path}/#{role.id}/edit"}
            variant="ghost"
            size="sm"
            icon="hero-pencil-square-mini"
            aria-label={"Edit #{role.name}"}
          >
            Edit
          </.button>
        </:action>
        <:action :let={role}>
          <.button
            :if={manageable?(@current_scope, role)}
            id={"delete-role-#{role.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-trash-mini"
            phx-click={JS.push("ask_delete", value: %{id: role.id})}
            aria-label={"Delete #{role.name}"}
          >
            Delete
          </.button>
        </:action>
      </.table>
    </div>

    <.confirm_dialog
      :if={@deleting}
      id="confirm-delete-role"
      title="Delete role"
      confirm_label="Delete role"
      on_confirm={JS.push("delete", value: %{id: @deleting.id})}
      on_cancel="cancel_delete"
    >
      Delete <strong>{@deleting.name}</strong>? Members who hold it lose its permissions.
    </.confirm_dialog>

    <.editor_dialog
      :if={@live_action in [:new, :edit] and @form}
      id="account-role-modal"
      title={@page_title}
      on_cancel={JS.patch(@roles_path)}
    >
      <.role_form
        form={@form}
        role={@editing}
        scope={@current_scope}
        selected={@selected}
        patch={@roles_path}
      />
    </.editor_dialog>
    """
  end
end
