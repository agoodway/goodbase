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
  Renders a checkbox per role. `selected` is the list of ticked role ids.

  With `keep_disabled`, a ticked role the caller cannot change is submitted
  through a hidden input, so saving an edit does not drop it: disabled
  checkboxes are not submitted by browsers.
  """
  attr :roles, :list, required: true
  attr :scope, :map, required: true
  attr :selected, :list, default: []
  attr :keep_disabled, :boolean, default: false

  def roles_checklist(assigns) do
    ~H"""
    <fieldset class="space-y-2">
      <legend class="mb-1.5 text-sm font-medium text-base-content">Roles</legend>
      <%= for role <- @roles do %>
        <% disabled? = not Authorization.covers_role?(@scope, role) %>
        <% checked? = role.id in @selected %>
        <label
          for={"role-#{role.id}"}
          class={[
            "flex items-start gap-2.5 rounded-lg border border-base-300/40 px-3 py-2",
            if(disabled?, do: "opacity-50", else: "cursor-pointer hover:bg-base-200/40")
          ]}
        >
          <input
            type="checkbox"
            id={"role-#{role.id}"}
            name="role_ids[]"
            value={role.id}
            checked={checked?}
            disabled={disabled?}
            class="checkbox checkbox-sm mt-0.5"
          />
          <input
            :if={@keep_disabled and disabled? and checked?}
            type="hidden"
            name="role_ids[]"
            value={role.id}
          />
          <span class="min-w-0">
            <span class="block text-sm font-medium">{role.name}</span>
            <span :if={role.description} class="block text-xs text-base-content/50">
              {role.description}
            </span>
          </span>
        </label>
      <% end %>
    </fieldset>
    """
  end

  @doc """
  Renders the modal body that edits `member`'s roles. Submitting sends
  `save_roles` to the page with the member's `id` and `role_ids`.
  """
  attr :member, :map, required: true
  attr :roles, :list, required: true
  attr :scope, :map, required: true
  attr :patch, :string, required: true

  def edit_roles_form(assigns) do
    ~H"""
    <div>
      <div class="flex items-center justify-between border-b border-base-300/40 px-6 py-5">
        <div>
          <h3
            id="account-user-roles-modal-title"
            class="text-base font-bold tracking-tight text-base-content"
          >
            Edit roles
          </h3>
          <p class="mt-0.5 text-xs text-base-content/50">{@member.user.email}</p>
        </div>
        <.link
          patch={@patch}
          class="btn btn-sm btn-circle btn-ghost text-base-content/40 hover:text-base-content"
          aria-label="close"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </.link>
      </div>

      <div class="px-6 py-5">
        <.form for={%{}} id="account-user-roles-form" phx-submit="save_roles">
          <input type="hidden" name="member_id" value={@member.id} />
          <.roles_checklist
            roles={@roles}
            scope={@scope}
            selected={Enum.map(@member.roles, & &1.id)}
            keep_disabled
          />
          <div class="mt-6 flex items-center justify-end gap-3 border-t border-base-300/40 pt-4">
            <.link patch={@patch} class="btn btn-sm btn-ghost">Cancel</.link>
            <.button variant="primary" class="btn btn-primary btn-sm" phx-disable-with="Saving...">
              Save roles
            </.button>
          </div>
        </.form>
      </div>
    </div>
    """
  end
end
