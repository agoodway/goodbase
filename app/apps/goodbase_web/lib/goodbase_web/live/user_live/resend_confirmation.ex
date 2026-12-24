defmodule GoodBaseWeb.UserLive.ResendConfirmation do
  @moduledoc """
  Lets an unconfirmed user request a fresh non-login email confirmation link.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.Mailer
  alias GoodBase.RateLimit
  alias GoodBaseWeb.ClientIP

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto max-w-sm space-y-4">
        <.header>
          Resend confirmation email
          <:subtitle>
            Remembered your confirmation? <.text_link navigate={~p"/users/log-in"}>Log in</.text_link>.
          </:subtitle>
        </.header>

        <.notice :if={local_mail_adapter?()} kind="info">
          You are running the local mail adapter. To see sent emails, visit <.text_link href="/dev/mailbox">the mailbox page</.text_link>.
        </.notice>

        <.notice :if={not @email_enabled?} id="confirmation-email-unavailable" kind="warning">
          You can't get a confirmation email right now because this site can't send email.
          Contact the site's administrator.
        </.notice>

        <.panel :if={@email_enabled?} title="Your email" icon="hero-envelope">
          <.form for={@form} id="resend_confirmation_form" phx-submit="send_confirmation">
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
              Resend confirmation instructions
            </.button>
          </.form>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Resend confirmation",
       email_enabled?: Mailer.enabled?(),
       form: to_form(%{"email" => ""}, as: "user"),
       client_ip: ClientIP.from_socket(socket)
     )}
  end

  @impl true
  def handle_event("send_confirmation", _, socket) when not socket.assigns.email_enabled?,
    do: {:noreply, socket}

  def handle_event("send_confirmation", %{"user" => %{"email" => email}}, socket) do
    checks = [
      {:confirmation_ip, socket.assigns.client_ip},
      {:confirmation_email, if(is_binary(email), do: email |> String.trim() |> String.downcase())}
    ]

    case RateLimit.check_all(checks) do
      :ok ->
        maybe_deliver_confirmation(email)

        info =
          "If your email is in our system and has not been confirmed yet, you will receive an email with instructions shortly."

        {:noreply,
         socket
         |> put_flash(:info, info)
         |> push_navigate(to: ~p"/users/log-in")}

      {:deny, _retry_after_ms} ->
        {:noreply,
         put_flash(socket, :error, "Too many confirmation requests. Please try again later.")}
    end
  end

  defp maybe_deliver_confirmation(email) do
    case Accounts.get_user_by_email(email) do
      %Accounts.User{confirmed_at: nil} = user ->
        Accounts.deliver_email_confirmation_instructions(user, &url(~p"/users/confirm/#{&1}"))

      _ ->
        :ok
    end
  end

  defp local_mail_adapter? do
    Application.get_env(:goodbase, GoodBase.Mailer)[:adapter] == Swoosh.Adapters.Local
  end
end
