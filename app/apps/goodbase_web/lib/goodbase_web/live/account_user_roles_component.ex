defmodule GoodBaseWeb.AccountUserRolesComponent do
  @moduledoc """
  Role pickers for the Users page: a checklist of the account's roles, and the
  form that edits one member's roles.

  The checklist submits `role_ids[]`. A role the caller does not cover is
  disabled; the server applies the escalation rule again on submit.
  """
  use GoodBaseWeb, :html

  alias GoodBase.Authorization

  @doc """
  Renders the account's roles as a `choice_group/1`. `selected` is the list
  of ticked role ids. With `keep_disabled`, a ticked role the caller cannot
  change is still submitted, so saving an edit does not drop it.
  """
  attr :roles, :list, required: true
  attr :scope, :map, required: true
  attr :selected, :list, default: []
  attr :keep_disabled, :boolean, default: false

  def roles_checklist(assigns) do
    assigns =
      assign(assigns, :options, Enum.map(assigns.roles, &role_option(&1, assigns.scope)))

    ~H"""
    <.choice_group
      legend="Roles"
      name="role_ids[]"
      options={@options}
      selected={@selected}
      keep_disabled={@keep_disabled}
    />
    """
  end

  defp role_option(role, scope) do
    %{
      id: "role-#{role.id}",
      value: role.id,
      label: role.name,
      description: role.description,
      disabled: not Authorization.covers_role?(scope, role)
    }
  end

  @doc """
  Renders the body of the dialog that edits `member`'s roles. Submitting
  sends `save_roles` to the page with the member's `id` and `role_ids`.
  """
  attr :member, :map, required: true
  attr :roles, :list, required: true
  attr :scope, :map, required: true
  attr :patch, :string, required: true

  def edit_roles_form(assigns) do
    ~H"""
    <p class="mb-4 font-mono text-xs text-muted">{@member.user.email}</p>
    <.form for={%{}} id="account-user-roles-form" phx-submit="save_roles">
      <input type="hidden" name="member_id" value={@member.id} />
      <.roles_checklist
        roles={@roles}
        scope={@scope}
        selected={Enum.map(@member.roles, & &1.id)}
        keep_disabled
      />
      <.dialog_actions>
        <.button patch={@patch} variant="ghost">Cancel</.button>
        <.button variant="primary" phx-disable-with="Saving...">Save roles</.button>
      </.dialog_actions>
    </.form>
    """
  end
end
