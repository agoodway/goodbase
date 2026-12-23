defmodule GoodBaseWeb.AccountUserFormComponent do
  @moduledoc """
  The form that adds a user to an account by email, with roles.

  The checklist shows only for a caller who may assign roles, and roles the
  caller does not cover are disabled. The server checks again on submit.
  """
  use GoodBaseWeb, :live_component

  import GoodBaseWeb.AccountUserRolesComponent, only: [roles_checklist: 1]

  alias GoodBase.Accounts
  alias GoodBase.Auth
  alias GoodBase.Authorization
  alias GoodBaseWeb.Shared.MemberDisplayHelpers

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    {:ok,
     socket
     |> assign_new(:error, fn -> nil end)
     |> assign_new(:selected, fn -> default_selected(assigns.current_scope, assigns.roles) end)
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
    %{current_account: account, current_scope: scope} = socket.assigns
    socket = assign(socket, selected: role_ids, error: nil)

    case Accounts.invite_user_to_account(scope, email, role_ids) do
      {:ok, account_user} ->
        Accounts.deliver_account_user_added_notification(
          account_user,
          account,
          url(~p"/dashboard/accounts/#{account.slug}"),
          set_password_url: &url(~p"/users/reset-password/#{&1}")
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

  defp invite_notice_text do
    cond do
      Auth.magic_link_enabled?() ->
        "They are added straight away and emailed a link to this account. Someone who has not used this address here before logs in with an emailed link."

      Auth.password_enabled?() ->
        "They are added straight away and emailed a link to this account. Someone who has not used this address here before will receive a link to set a password."

      true ->
        "They are added straight away and emailed a link to this account."
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <p class="mb-4 text-sm text-muted">Add a user to {@current_account.name}.</p>
      <.form
        for={@form}
        id="account-user-form"
        phx-target={@myself}
        phx-change="validate"
        phx-submit="save"
      >
        <.input field={@form[:email]} type="email" label="Email address" required />
        <.roles_checklist
          :if={Authorization.can?(@current_scope, "members:assign_roles")}
          roles={@roles}
          scope={@current_scope}
          selected={@selected}
        />

        <div :if={@error} id="account-user-form-error" class="ui-field-error mb-4" role="alert">
          <.icon name="hero-exclamation-circle-mini" class="size-4 shrink-0" />
          {@error}
        </div>

        <.notice kind="info">
          {invite_notice_text()}
        </.notice>

        <.dialog_actions>
          <.button patch={@patch} variant="ghost">Cancel</.button>
          <.button variant="primary" icon="hero-paper-airplane-mini" phx-disable-with="Adding...">
            Add user
          </.button>
        </.dialog_actions>
      </.form>
    </div>
    """
  end
end
