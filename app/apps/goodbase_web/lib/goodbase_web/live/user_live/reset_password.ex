defmodule GoodBaseWeb.UserLive.ResetPassword do
  @moduledoc """
  Sets or resets a user's password from a `"reset_password"` (60-minute) or
  `"set_password"` (7-day invite) token.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.Auth
  alias GoodBaseWeb.UserAuth

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto max-w-sm space-y-4">
        <.header>
          {if @setting_initial_password?, do: "Set your password", else: "Reset password"}
          <:subtitle>{@user.email}</:subtitle>
        </.header>

        <.panel title="New password" icon="hero-lock-closed">
          <.form
            for={@form}
            id="reset_password_form"
            phx-change="validate"
            phx-submit="reset_password"
          >
            <.input
              field={@form[:password]}
              type="password"
              label="New password"
              autocomplete="new-password"
              spellcheck="false"
              required
              phx-mounted={JS.focus()}
            />
            <.input
              field={@form[:password_confirmation]}
              type="password"
              label="Confirm new password"
              autocomplete="new-password"
              spellcheck="false"
              required
            />
            <.button variant="primary" class="w-full" phx-disable-with="Saving...">
              {if @setting_initial_password?, do: "Set password", else: "Reset password"}
            </.button>
          </.form>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def mount(%{"token" => token}, _session, socket) do
    cond do
      not Auth.password_enabled?() ->
        {:ok,
         socket
         |> put_flash(:error, "Password login is currently disabled.")
         |> redirect(to: ~p"/users/log-in")}

      user = Accounts.get_user_by_reset_password_token(token) ->
        changeset = Accounts.change_user_password(user, %{}, hash_password: false)

        {:ok,
         socket
         |> assign(
           page_title:
             if(is_nil(user.hashed_password), do: "Set password", else: "Reset password"),
           user: user,
           token: token,
           setting_initial_password?: is_nil(user.hashed_password),
           root_menu_auth: false
         )
         |> assign_form(changeset)}

      true ->
        {:ok,
         socket
         |> put_flash(:error, "Reset password link is invalid or it has expired.")
         |> redirect(to: ~p"/users/log-in")}
    end
  end

  @impl true
  def handle_event("validate", %{"user" => user_params}, socket) do
    changeset =
      socket.assigns.user
      |> Accounts.change_user_password(user_params, hash_password: false)
      |> Map.put(:action, :validate)

    {:noreply, assign_form(socket, changeset)}
  end

  def handle_event("reset_password", %{"user" => user_params}, socket) do
    cond do
      not Auth.password_enabled?() ->
        {:noreply,
         socket
         |> put_flash(:error, "Password login is currently disabled.")
         |> push_navigate(to: ~p"/users/log-in")}

      user = Accounts.get_user_by_reset_password_token(socket.assigns.token) ->
        case Accounts.reset_user_password(user, user_params) do
          {:ok, {_updated_user, expired_tokens}} ->
            UserAuth.disconnect_sessions(expired_tokens)

            {:noreply,
             socket
             |> put_flash(:info, "Password reset successfully.")
             |> push_navigate(to: ~p"/users/log-in")}

          {:error, changeset} ->
            {:noreply, assign_form(socket, Map.put(changeset, :action, :insert))}
        end

      true ->
        {:noreply,
         socket
         |> put_flash(:error, "Reset password link is invalid or it has expired.")
         |> push_navigate(to: ~p"/users/log-in")}
    end
  end

  defp assign_form(socket, %Ecto.Changeset{} = changeset) do
    assign(socket, :form, to_form(changeset, as: "user"))
  end
end
