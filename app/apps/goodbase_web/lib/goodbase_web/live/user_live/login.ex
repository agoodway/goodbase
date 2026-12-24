defmodule GoodBaseWeb.UserLive.Login do
  @moduledoc """
  The log-in page, rendering whichever built-in and pluggable login methods are
  enabled in `GoodBase.Auth`.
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
          Log in
          <:subtitle :if={@reauthenticating? or @self_registration_available?}>
            <%= if @reauthenticating? do %>
              You need to reauthenticate to perform sensitive actions on your account.
            <% else %>
              Don't have an account? <.text_link navigate={~p"/users/register"}>Sign up</.text_link>
              for an account now.
            <% end %>
          </:subtitle>
        </.header>

        <.notice :if={local_mail_adapter?() and @magic_link_enabled?} kind="info">
          You are running the local mail adapter. To see sent emails, visit <.text_link href="/dev/mailbox">the mailbox page</.text_link>.
        </.notice>

        <.notice :if={@unconfirmed_email} id="unconfirmed-email-notice" kind="info">
          Didn't receive your confirmation email?
          <.text_link id="resend-confirmation-link" navigate={~p"/users/confirm"}>
            Resend confirmation email
          </.text_link>
        </.notice>

        <.notice :if={not @any_method_visible?} id="no-login-methods-notice" kind="error">
          No login methods are currently available. Please contact an administrator.
        </.notice>

        <.notice
          :if={@magic_link_enabled? and not @email_enabled?}
          id="email-link-unavailable"
          kind="warning"
        >
          You can't log in with an email link right now because this site can't send email.
          Contact the site's administrator if you have no other way to log in.
        </.notice>

        <.panel
          :if={@magic_link_enabled? and @email_enabled?}
          title="Email link"
          icon="hero-envelope"
        >
          <.form
            :let={f}
            for={@form}
            id="login_form_magic"
            action={~p"/users/log-in"}
            phx-submit="submit_magic"
          >
            <.input
              readonly={@reauthenticating?}
              field={f[:email]}
              type="email"
              label="Email"
              autocomplete="username"
              spellcheck="false"
              required
              phx-mounted={JS.focus()}
            />
            <.button variant="primary" class="w-full">Log in with email</.button>
          </.form>
        </.panel>

        <.panel :if={@password_enabled?} title="Password" icon="hero-lock-closed">
          <.form
            :let={f}
            for={@form}
            id="login_form_password"
            action={~p"/users/log-in"}
            phx-submit="submit_password"
            phx-trigger-action={@trigger_submit}
          >
            <.input
              readonly={@reauthenticating?}
              field={f[:email]}
              id="login_form_password_email"
              type="email"
              label="Email"
              autocomplete="username"
              spellcheck="false"
              required
              phx-mounted={if !(@magic_link_enabled? and @email_enabled?), do: JS.focus()}
            />
            <.input
              field={@form[:password]}
              type="password"
              label="Password"
              autocomplete="current-password"
              spellcheck="false"
            />
            <.button variant="primary" class="w-full" name={@form[:remember_me].name} value="true">
              Log in and stay logged in
            </.button>
            <.button class="mt-2 w-full">Log in only this time</.button>
          </.form>
          <div class="mt-3 text-center text-xs text-muted">
            <.text_link id="forgot-password-link" navigate={~p"/users/reset-password"}>
              Forgot your password?
            </.text_link>
          </div>
        </.panel>

        <GoodBaseWeb.LoginMethods.buttons
          link_methods={@link_methods}
          component_methods={@component_methods}
          email={@email}
          current_scope={@current_scope}
          reauthenticating?={@reauthenticating?}
          password_enabled?={@password_enabled?}
          magic_link_enabled?={@magic_link_enabled?}
        />
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def mount(_params, _session, socket) do
    email =
      Phoenix.Flash.get(socket.assigns.flash, :email) ||
        get_in(socket.assigns, [:current_scope, Access.key(:user), Access.key(:email)])

    unconfirmed_email = Phoenix.Flash.get(socket.assigns.flash, :unconfirmed_email)
    reauthenticating? = !!socket.assigns.current_scope
    magic_link_enabled? = Auth.magic_link_enabled?()
    password_enabled? = Auth.password_enabled?()
    self_registration_available? = Auth.self_registration_available?()
    pluggable_methods = Auth.enabled_methods(sudo: reauthenticating?)
    {component_methods, link_methods} = GoodBaseWeb.LoginMethods.split(pluggable_methods)

    any_method_visible? =
      magic_link_enabled? or password_enabled? or link_methods != [] or component_methods != []

    form = to_form(%{"email" => email}, as: "user")

    {:ok,
     assign(socket,
       page_title: "Log in",
       email: email,
       unconfirmed_email: unconfirmed_email,
       reauthenticating?: reauthenticating?,
       magic_link_enabled?: magic_link_enabled?,
       email_enabled?: Mailer.enabled?(),
       password_enabled?: password_enabled?,
       self_registration_available?: self_registration_available?,
       link_methods: link_methods,
       component_methods: component_methods,
       any_method_visible?: any_method_visible?,
       form: form,
       trigger_submit: false,
       client_ip: ClientIP.from_socket(socket)
     )}
  end

  @impl true
  def handle_event("submit_password", _params, socket) do
    if Auth.password_enabled?() do
      {:noreply, assign(socket, :trigger_submit, true)}
    else
      {:noreply, put_flash(socket, :error, "Password login is currently disabled.")}
    end
  end

  def handle_event("submit_magic", _, socket) when not socket.assigns.email_enabled?,
    do: {:noreply, socket}

  def handle_event("submit_magic", %{"user" => %{"email" => email}}, socket) do
    if Auth.magic_link_enabled?() do
      send_magic_link(socket, email)
    else
      {:noreply, put_flash(socket, :error, "Email link login is currently disabled.")}
    end
  end

  defp send_magic_link(socket, email) do
    checks = [
      {:magic_link_ip, socket.assigns.client_ip},
      {:magic_link_email, if(is_binary(email), do: email |> String.trim() |> String.downcase())}
    ]

    case RateLimit.check_all(checks) do
      :ok ->
        maybe_deliver_magic_link(email)

        info =
          "If your email is in our system, you will receive instructions for logging in shortly."

        {:noreply,
         socket
         |> put_flash(:info, info)
         |> push_navigate(to: ~p"/users/log-in")}

      {:deny, _retry_after_ms} ->
        {:noreply,
         put_flash(socket, :error, "Too many login link requests. Please try again later.")}
    end
  end

  defp maybe_deliver_magic_link(email) do
    if user = Accounts.get_user_by_email(email) do
      Accounts.deliver_login_instructions(user, &url(~p"/users/log-in/#{&1}"))
    end
  end

  defp local_mail_adapter? do
    Application.get_env(:goodbase, GoodBase.Mailer)[:adapter] == Swoosh.Adapters.Local
  end
end
