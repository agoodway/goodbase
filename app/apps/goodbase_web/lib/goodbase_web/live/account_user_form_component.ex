defmodule GoodBaseWeb.AccountUserFormComponent do
  @moduledoc """
  The form that adds a user to an account by email, with roles.

  The checklist shows only for a caller who may assign roles, and roles the
  caller does not cover are disabled. The server checks again on submit.
  """
  use GoodBaseWeb, :live_component

  import GoodBaseWeb.AccountUserRolesComponent, only: [roles_checklist: 1]

  alias GoodBase.Accounts
  alias GoodBase.Authorization
  alias GoodBaseWeb.Shared.MemberDisplayHelpers

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    {:ok,
     socket
     |> assign_new(:error, fn -> nil end)
     |> assign_new(:selected, fn -> default_selected(assigns.scope, assigns.roles) end)
     |> assign_new(:form, fn -> to_form(%{"email" => ""}) end)}
  end

  # Member is ticked by default, when the caller may hand it out.
  defp default_selected(scope, roles) do
    for %{template_key: "member"} = role <- roles,
        Authorization.covers_role?(scope, role),
        do: role.id
  end

  @impl true
  def handle_event("validate", params, socket) do
    {:noreply,
     assign(socket,
       form: to_form(%{"email" => string(params["email"])}),
       selected: role_ids(params)
     )}
  end

  def handle_event("save", params, socket) do
    email = string(params["email"])
    role_ids = role_ids(params)
    %{account: account, scope: scope} = socket.assigns
    socket = assign(socket, selected: role_ids, error: nil)

    case Accounts.invite_user_to_account(scope, email, role_ids) do
      {:ok, account_user} ->
        Accounts.deliver_account_user_added_notification(
          account_user,
          account,
          url(~p"/dashboard/accounts/#{account.slug}")
        )

        {:noreply,
         socket
         |> put_flash(:info, "User added to account.")
         |> push_patch(to: socket.assigns.patch)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, with_errors(socket, %{"email" => email}, form_errors(changeset))}

      {:error, reason} ->
        {:noreply,
         assign(socket,
           form: to_form(%{"email" => email}),
           error: error_message(reason)
         )}
    end
  end

  # Here :not_found can only mean a role id was not found.
  defp error_message(:not_found), do: "Role not found."
  defp error_message(reason), do: MemberDisplayHelpers.error_message(reason)

  # Only strings: a forged event can send anything.
  defp role_ids(%{"role_ids" => ids}) when is_list(ids),
    do: ids |> Enum.filter(&is_binary/1) |> Enum.reject(&(&1 == ""))

  defp role_ids(_params), do: []

  defp string(value) when is_binary(value), do: String.trim(value)
  defp string(_value), do: ""

  defp with_errors(socket, params, errors) do
    assign(socket, :form, to_form(params, errors: errors, action: :validate))
  end

  defp form_errors(changeset) do
    Enum.map(changeset.errors, fn
      {:user_id, {_message, opts}} ->
        if opts[:constraint] == :unique,
          do: {:email, {"This user is already a member of the account", []}},
          else: {:email, {"could not be added", []}}

      {:email, error} ->
        {:email, error}

      {_field, error} ->
        {:email, error}
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <div class="flex items-center justify-between border-b border-base-300/40 px-6 py-5">
        <div class="flex items-center gap-3.5">
          <div class="flex size-10 items-center justify-center rounded-xl bg-primary/10 ring-1 ring-primary/20">
            <.icon name="hero-user-plus-mini" class="size-5 text-primary" />
          </div>
          <div>
            <h3
              id="account-user-modal-title"
              class="text-base font-bold tracking-tight text-base-content"
            >
              {@title}
            </h3>
            <p class="mt-0.5 text-xs text-base-content/50">Add a user to {@account.name}</p>
          </div>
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
        <.form
          for={@form}
          id="account-user-form"
          phx-target={@myself}
          phx-change="validate"
          phx-submit="save"
        >
          <div class="space-y-4">
            <.input field={@form[:email]} type="email" label="Email address" required />
            <.roles_checklist
              :if={Authorization.can?(@scope, "members:assign_roles")}
              roles={@roles}
              scope={@scope}
              selected={@selected}
            />

            <p
              :if={@error}
              id="account-user-form-error"
              class="rounded-lg border border-error/30 bg-error/10 px-4 py-3 text-sm text-error"
            >
              {@error}
            </p>

            <p class="rounded-lg border border-base-300/40 bg-base-200/30 px-4 py-3 text-xs leading-relaxed text-base-content/60">
              They are added straight away and emailed a link to this account. Someone
              who has not used this address here before logs in with an emailed link.
            </p>
          </div>

          <div class="mt-6 flex items-center justify-end gap-3 border-t border-base-300/40 pt-4">
            <.link patch={@patch} class="btn btn-sm btn-ghost">Cancel</.link>
            <.button
              variant="primary"
              class="btn btn-primary btn-sm gap-1.5"
              phx-disable-with="Adding..."
            >
              <.icon name="hero-paper-airplane-mini" class="size-4" /> Add User
            </.button>
          </div>
        </.form>
      </div>
    </div>
    """
  end
end
