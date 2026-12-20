defmodule GoodBaseWeb.Admin.UsersLive.Show do
  @moduledoc "Profile, memberships and configured sections for an installation user."
  use GoodBaseWeb, :live_view
  alias GoodBase.Accounts

  @impl true
  def mount(%{"id" => id}, _session, socket), do: {:ok, load_user(socket, id)}

  defp load_user(socket, id) do
    case Accounts.get_user(id) do
      nil ->
        socket |> put_flash(:error, "User not found.") |> redirect(to: ~p"/admin/users")

      user ->
        assign(socket,
          page_title: user.email,
          user: user,
          memberships: Accounts.list_user_memberships(user),
          confirm?: false
        )
    end
  end

  @impl true
  def handle_info({:section_flash, kind, message}, socket)
      when kind in [:info, :error] and is_binary(message),
      do: {:noreply, put_flash(socket, kind, message)}

  def handle_info(:record_updated, socket),
    do: {:noreply, load_user(socket, socket.assigns.user.id)}

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def handle_event("ask", _, socket), do: {:noreply, assign(socket, confirm?: true)}
  def handle_event("cancel", _, socket), do: {:noreply, assign(socket, confirm?: false)}

  def handle_event("change_access", _, %{assigns: %{confirm?: true, user: user}} = socket) do
    case Accounts.AdminAccess.change(socket.assigns.current_scope, user, not user.superadmin) do
      {:ok, _} ->
        {:noreply, socket |> load_user(user.id) |> put_flash(:info, "Access updated.")}

      {:error, _} ->
        {:noreply,
         socket
         |> assign(confirm?: false)
         |> put_flash(:error, "Access could not be updated. Sign in again and retry.")}
    end
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(
        assigns,
        :action,
        if(assigns.user.superadmin,
          do: "Revoke superadmin access",
          else: "Grant superadmin access"
        )
      )

    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="User details" active={:users}>
      <.panel title="Profile">
        <p class="break-all">{@user.email}</p>
        <.status_badge>{if @user.confirmed_at, do: "Confirmed", else: "Unconfirmed"}</.status_badge>
        <.status_badge :if={@user.superadmin} kind="primary">Superadmin</.status_badge>
        <.button :if={@user.id != @current_scope.user.id} phx-click="ask" variant="outline">{@action}</.button>
      </.panel>
      <.panel title="Accounts">
        <p :if={@memberships == []} class="text-muted">No account memberships.</p>
        <div :for={membership <- @memberships}>
          <.text_link navigate={~p"/admin/accounts/#{membership.account.id}"}>{membership.account.name}</.text_link>
          <.status_badge :if={membership.locked_at}>Locked</.status_badge>
          <.status_badge :if={membership.account.status == :suspended}>Suspended</.status_badge>
        </div>
      </.panel>
      <GoodBaseWeb.SettingsSections.panels
        config={:admin_user_sections}
        current_scope={@current_scope}
        record={%{user: @user}}
      />
      <.confirm_dialog
        :if={@confirm?}
        id="change-access"
        title={@action}
        confirm_label={@action}
        on_confirm="change_access"
        on_cancel="cancel"
      >
        {@action} for {@user.email}?
      </.confirm_dialog>
    </Layouts.admin>
    """
  end
end
