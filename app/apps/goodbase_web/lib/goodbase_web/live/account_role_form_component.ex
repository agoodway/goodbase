defmodule GoodBaseWeb.AccountRoleFormComponent do
  @moduledoc """
  The form body of the Roles page modal: name, description and the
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
  Renders the modal body. `role` is the role being edited, or `nil` for a new
  one; its `lock_version` is submitted so a stale save is refused.
  `selected` is the list of ticked permission names.
  """
  attr :form, :map, required: true
  attr :role, :map, default: nil
  attr :title, :string, required: true
  attr :scope, :map, required: true
  attr :selected, :list, default: []
  attr :patch, :string, required: true

  def role_form(assigns) do
    ~H"""
    <div>
      <div class="flex items-center justify-between border-b border-base-300/40 px-6 py-5">
        <h3
          id="account-role-modal-title"
          class="text-base font-bold tracking-tight text-base-content"
        >
          {@title}
        </h3>
        <.link
          patch={@patch}
          class="btn btn-sm btn-circle btn-ghost text-base-content/40 hover:text-base-content"
          aria-label="close"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </.link>
      </div>

      <div class="max-h-[70vh] overflow-y-auto px-6 py-5">
        <.form for={@form} id="account-role-form" phx-change="validate" phx-submit="save">
          <input
            :if={@role}
            type="hidden"
            id="role-lock-version"
            name="role[lock_version]"
            value={@role.lock_version}
          />
          <div class="space-y-4">
            <.input field={@form[:name]} type="text" label="Name" required />
            <.input field={@form[:description]} type="textarea" label="Description" />
            <.permissions_checklist scope={@scope} selected={@selected} />
          </div>
          <div class="mt-6 flex items-center justify-end gap-3 border-t border-base-300/40 pt-4">
            <.link patch={@patch} class="btn btn-sm btn-ghost">Cancel</.link>
            <.button variant="primary" class="btn btn-primary btn-sm" phx-disable-with="Saving...">
              Save role
            </.button>
          </div>
        </.form>
      </div>
    </div>
    """
  end

  @doc "Renders a group of checkboxes per feature in the catalog."
  attr :scope, :map, required: true
  attr :selected, :list, default: []

  def permissions_checklist(assigns) do
    assigns = assign(assigns, :groups, Authorization.Catalog.grouped())

    ~H"""
    <div class="space-y-4">
      <fieldset :for={{feature, permissions} <- @groups} id={"permissions-#{feature.key()}"}>
        <legend class="mb-1.5 text-sm font-medium text-base-content">{feature.name()}</legend>
        <div class="space-y-1.5">
          <%= for permission <- permissions do %>
            <% disabled? = not Authorization.can?(@scope, permission.name) %>
            <label
              for={permission_id(permission.name)}
              class={[
                "flex items-start gap-2.5 rounded-lg border border-base-300/40 px-3 py-2",
                if(disabled?, do: "opacity-50", else: "cursor-pointer hover:bg-base-200/40")
              ]}
            >
              <input
                type="checkbox"
                id={permission_id(permission.name)}
                name="role[permissions][]"
                value={permission.name}
                checked={permission.name in @selected}
                disabled={disabled?}
                class="checkbox checkbox-sm mt-0.5"
              />
              <span class="text-sm">{permission.description}</span>
            </label>
          <% end %>
        </div>
      </fieldset>
    </div>
    """
  end

  defp permission_id(name), do: "permission-" <> String.replace(name, ":", "-")
end
