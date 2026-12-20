defmodule GoodBaseWeb.UserLive.ConfirmEmail do
  @moduledoc """
  Confirms a user's email address from a non-login `"confirm"` token without
  creating a session.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto max-w-sm space-y-4">
        <.header>
          Confirm your email
          <:subtitle>{@user.email}</:subtitle>
        </.header>

        <.panel title="Email confirmation" icon="hero-check-badge">
          <.form for={@form} id="confirm_email_form" phx-submit="confirm">
            <p class="mb-4 text-sm text-muted">
              Click below to confirm your email address.
            </p>
            <.button variant="primary" class="w-full" phx-disable-with="Confirming...">
              Confirm my email
            </.button>
          </.form>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def mount(%{"token" => token}, _session, socket) do
    if user = Accounts.get_user_by_email_confirmation_token(token) do
      {:ok,
       assign(socket,
         page_title: "Confirm email",
         user: user,
         token: token,
         form: to_form(%{}, as: "user"),
         root_menu_auth: false
       )}
    else
      destination =
        if match?(%{user: user} when not is_nil(user), socket.assigns.current_scope),
          do: ~p"/dashboard",
          else: ~p"/users/log-in"

      {:ok,
       socket
       |> put_flash(:error, "Confirmation link is invalid or it has expired.")
       |> redirect(to: destination)}
    end
  end

  @impl true
  def handle_event("confirm", _params, socket) do
    case Accounts.confirm_user_by_token(socket.assigns.token) do
      {:ok, confirmed_user} ->
        destination =
          if match?(
               %{user: %{id: id}} when id == confirmed_user.id,
               socket.assigns.current_scope
             ),
             do: ~p"/dashboard",
             else: ~p"/users/log-in"

        {:noreply,
         socket
         |> put_flash(:info, "Email confirmed successfully.")
         |> push_navigate(to: destination)}

      {:error, _reason} ->
        {:noreply,
         socket
         |> put_flash(:error, "Confirmation link is invalid or it has expired.")
         |> push_navigate(to: ~p"/users/log-in")}
    end
  end
end
