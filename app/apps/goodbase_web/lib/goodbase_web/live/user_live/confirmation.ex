defmodule GoodBaseWeb.UserLive.Confirmation do
  @moduledoc """
  Confirms a login link and logs the user in.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.Auth

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto max-w-sm space-y-4">
        <.header>Welcome {@user.email}</.header>

        <.form
          :if={!@user.confirmed_at}
          for={@form}
          id="confirmation_form"
          phx-mounted={JS.focus_first()}
          phx-submit="submit"
          action={~p"/users/log-in?_action=confirmed"}
          phx-trigger-action={@trigger_submit}
        >
          <input type="hidden" name={@form[:token].name} value={@form[:token].value} />
          <.button
            name={@form[:remember_me].name}
            value="true"
            phx-disable-with="Confirming..."
            variant="primary"
            class="w-full"
          >
            Confirm and stay logged in
          </.button>
          <.button phx-disable-with="Confirming..." class="mt-2 w-full">
            Confirm and log in only this time
          </.button>
        </.form>

        <.form
          :if={@user.confirmed_at}
          for={@form}
          id="login_form"
          phx-submit="submit"
          phx-mounted={JS.focus_first()}
          action={~p"/users/log-in"}
          phx-trigger-action={@trigger_submit}
        >
          <input type="hidden" name={@form[:token].name} value={@form[:token].value} />
          <%= if @current_scope do %>
            <.button phx-disable-with="Logging in..." variant="primary" class="w-full">
              Log in
            </.button>
          <% else %>
            <.button
              name={@form[:remember_me].name}
              value="true"
              phx-disable-with="Logging in..."
              variant="primary"
              class="w-full"
            >
              Keep me logged in on this device
            </.button>
            <.button phx-disable-with="Logging in..." class="mt-2 w-full">
              Log me in only this time
            </.button>
          <% end %>
        </.form>

        <.notice :if={!@user.confirmed_at and @password_enabled?}>
          If you prefer passwords, you can set one in your settings after logging in.
        </.notice>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def mount(%{"token" => token}, _session, socket) do
    cond do
      not Auth.magic_link_enabled?() ->
        {:ok,
         socket
         |> put_flash(:error, "Email link login is currently disabled.")
         |> push_navigate(to: ~p"/users/log-in")}

      user = Accounts.get_user_by_magic_link_token(token) ->
        form = to_form(%{"token" => token}, as: "user")

        {:ok,
         assign(socket,
           page_title: "Log in",
           user: user,
           password_enabled?: Auth.password_enabled?(),
           form: form,
           trigger_submit: false,
           root_menu_auth: false
         ), temporary_assigns: [form: nil]}

      true ->
        {:ok,
         socket
         |> put_flash(:error, "Magic link is invalid or it has expired.")
         |> push_navigate(to: ~p"/users/log-in")}
    end
  end

  @impl true
  def handle_event("submit", %{"user" => params}, socket) do
    {:noreply, assign(socket, form: to_form(params, as: "user"), trigger_submit: true)}
  end
end
