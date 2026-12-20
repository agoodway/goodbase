defmodule GoodBaseWeb.AccountRoleFormComponent do
  @moduledoc """
  The form body of the Roles page dialog: name, description and the
  permission checklist grouped by feature.

  Function components only; the page owns the state and handles `validate`
  and `save`. A permission the editor does not hold is disabled, and the
  server applies the escalation rule again on save. A disabled box is not
  submitted, so the form only ever opens on a role the editor fully covers
  (the page refuses to open any other), where every stored grant is one the
  editor can tick.
  """
  use GoodBaseWeb, :html

  alias GoodBase.Authorization

  @doc """
  Renders the dialog body. `role` is the role being edited, or `nil` for a new
  one; its `lock_version` is submitted so a stale save is refused.
  `selected` is the list of ticked permission names.
  """
  attr :form, :map, required: true
  attr :role, :map, default: nil
  attr :scope, :map, required: true
  attr :selected, :list, default: []
  attr :patch, :string, required: true

  def role_form(assigns) do
    ~H"""
    <.form for={@form} id="account-role-form" phx-change="validate" phx-submit="save">
      <input
        :if={@role}
        type="hidden"
        id="role-lock-version"
        name="role[lock_version]"
        value={@role.lock_version}
      />
      <.input field={@form[:name]} type="text" label="Name" required />
      <.input field={@form[:description]} type="textarea" label="Description" />
      <.permissions_checklist scope={@scope} selected={@selected} />
      <.dialog_actions>
        <.button patch={@patch} variant="ghost">Cancel</.button>
        <.button variant="primary" phx-disable-with="Saving...">Save role</.button>
      </.dialog_actions>
    </.form>
    """
  end

  @doc "Renders a group of checkboxes per feature allowed for the account."
  attr :scope, :map, required: true
  attr :selected, :list, default: []

  def permissions_checklist(assigns) do
    assigns = assign(assigns, :groups, Authorization.allowed_grouped(assigns.scope))

    ~H"""
    <p :if={@groups == []} class="text-sm text-muted">
      No permissions are enabled for this account.
    </p>
    <.choice_group
      :for={{feature, permissions} <- @groups}
      id={"permissions-#{feature.key()}"}
      legend={feature.name()}
      name="role[permissions][]"
      options={Enum.map(permissions, &permission_option(&1, @scope))}
      selected={@selected}
    />
    """
  end

  defp permission_option(permission, scope) do
    %{
      id: permission_id(permission.name),
      value: permission.name,
      label: permission.description,
      disabled: not Authorization.can?(scope, permission.name)
    }
  end

  defp permission_id(name), do: "permission-" <> String.replace(name, ":", "-")
end
