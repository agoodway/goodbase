defmodule GoodBaseWeb.UserLive.ForgotPassword do
  @moduledoc """
  Lets users request a password reset link by email when password login is
  enabled.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.Auth
  alias GoodBase.Mailer
  alias GoodBase.RateLimit
  alias GoodBaseWeb.ClientIP

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto max-w-sm space-y-4">
        <.header>
          Forgot your password?
          <:subtitle>
            <span :if={@email_enabled?}>We'll send a password reset link to your inbox.</span>
            <.text_link navigate={~p"/users/log-in"}>Back to log in</.text_link>.
          </:subtitle>
        </.header>

        <.notice :if={local_mail_adapter?()} kind="info">
          You are running the local mail adapter. To see sent emails, visit <.text_link href="/dev/mailbox">the mailbox page</.text_link>.
        </.notice>

        <.notice :if={not @email_enabled?} id="reset-email-unavailable" kind="warning">
          You can't reset your password right now because this site can't send email.
          Contact the site's administrator.
        </.notice>

        <.panel :if={@email_enabled?} title="Reset password" icon="hero-key">
          <.form for={@form} id="forgot_password_form" phx-submit="send_reset">
            <.input
              field={@form[:email]}
              type="email"
              label="Email"
              autocomplete="username"
              spellcheck="false"
              required
              phx-mounted={JS.focus()}
            />
            <.button variant="primary" class="w-full" phx-disable-with="Sending...">
              Send reset instructions
            </.button>
          </.form>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def mount(_params, _session, socket) do
    if Auth.password_enabled?() do
      {:ok,
       assign(socket,
         page_title: "Forgot password",
         email_enabled?: Mailer.enabled?(),
         form: to_form(%{"email" => ""}, as: "user"),
         client_ip: ClientIP.from_socket(socket)
       )}
    else
      {:ok,
       socket
       |> put_flash(:error, "Password login is currently disabled.")
       |> redirect(to: ~p"/users/log-in")}
    end
  end

  @impl true
  def handle_event("send_reset", _, socket) when not socket.assigns.email_enabled?,
    do: {:noreply, socket}

  def handle_event("send_reset", %{"user" => %{"email" => email}}, socket) do
    if Auth.password_enabled?() do
      send_password_reset(socket, email)
    else
      {:noreply,
       socket
       |> put_flash(:error, "Password login is currently disabled.")
       |> push_navigate(to: ~p"/users/log-in")}
    end
  end

  defp send_password_reset(socket, email) do
    checks = [
      {:password_reset_ip, socket.assigns.client_ip},
      {:password_reset_email,
       if(is_binary(email), do: email |> String.trim() |> String.downcase())}
    ]

    case RateLimit.check_all(checks) do
      :ok ->
        maybe_deliver_reset(email)

        info =
          "If your email is in our system, you will receive instructions to reset your password shortly."

        {:noreply,
         socket
         |> put_flash(:info, info)
         |> push_navigate(to: ~p"/users/log-in")}

      {:deny, _retry_after_ms} ->
        {:noreply,
         put_flash(socket, :error, "Too many password reset requests. Please try again later.")}
    end
  end

  defp maybe_deliver_reset(email) do
    if user = Accounts.get_user_by_email(email) do
      Accounts.deliver_user_reset_password_instructions(
        user,
        &url(~p"/users/reset-password/#{&1}")
      )
    end
  end

  defp local_mail_adapter? do
    Application.get_env(:goodbase, GoodBase.Mailer)[:adapter] == Swoosh.Adapters.Local
  end
end
