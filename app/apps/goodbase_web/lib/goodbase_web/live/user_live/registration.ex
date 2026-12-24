defmodule GoodBaseWeb.UserLive.Registration do
  @moduledoc """
  The registration page. Supports email-link registration when magic-link login
  is enabled and email+password registration in password-only mode. Shows a
  notice instead of the form when registering needs an email that
  `GoodBase.Mailer` cannot send.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.Accounts.User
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
          Register for an account
          <:subtitle>
            Already registered? <.text_link navigate={~p"/users/log-in"}>Log in</.text_link>
            to your account now.
          </:subtitle>
        </.header>

        <.registration_slot position={:above_form} form={@form} current_scope={@current_scope} />
        <.notice :if={@email_unavailable?} id="registration-email-unavailable" kind="warning">
          You can't sign up with email right now because this site can't send email.
          Contact the site's administrator.
        </.notice>
        <.panel
          :if={not @email_unavailable?}
          title={if @password_mode?, do: "Account details", else: "Your email"}
          icon={if @password_mode?, do: "hero-lock-closed", else: "hero-envelope"}
        >
          <.form
            for={@form}
            id="registration_form"
            action={~p"/users/register"}
            method="post"
            phx-submit="save"
            phx-change="validate"
            phx-trigger-action={@trigger_submit}
          >
            <.input
              field={@form[:email]}
              type="email"
              label="Email"
              autocomplete="username"
              spellcheck="false"
              required
              phx-mounted={JS.focus()}
            />

            <.input
              :if={@password_mode?}
              field={@form[:password]}
              type="password"
              label="Password"
              autocomplete="new-password"
              spellcheck="false"
              required
            />

            <.input
              :if={@password_mode?}
              field={@form[:password_confirmation]}
              type="password"
              label="Confirm password"
              autocomplete="new-password"
              spellcheck="false"
              required
            />

            <.registration_slot position={:in_form} form={@form} current_scope={@current_scope} />
            <.button variant="primary" class="w-full" phx-disable-with="Creating account...">
              Create an account
            </.button>
          </.form>
        </.panel>
        <.registration_slot position={:below_form} form={@form} current_scope={@current_scope} />
        <GoodBaseWeb.LoginMethods.buttons
          link_methods={@link_methods}
          component_methods={@component_methods}
          email={@form[:email].value}
          current_scope={@current_scope}
          reauthenticating?={false}
          password_enabled?={@password_mode?}
          magic_link_enabled?={not @password_mode?}
        />
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def mount(_params, _session, %{assigns: %{current_scope: %{user: user}}} = socket)
      when not is_nil(user) do
    {:ok, redirect(socket, to: GoodBaseWeb.UserAuth.signed_in_path(socket))}
  end

  def mount(_params, _session, socket) do
    if Auth.self_registration_available?() do
      {components, links} =
        Auth.enabled_methods(sudo: false)
        |> Enum.filter(&Auth.Catalog.call_optional(&1, :show_on_registration?, true))
        |> GoodBaseWeb.LoginMethods.split()

      password_mode? = not Auth.magic_link_enabled?()
      changeset = registration_changeset(password_mode?, %{})

      {:ok,
       socket
       |> assign(component_methods: components, link_methods: links)
       |> assign(:page_title, "Register")
       |> assign(:password_mode?, password_mode?)
       |> assign(:email_unavailable?, email_unavailable?())
       |> assign(:trigger_submit, false)
       |> assign(:client_ip, ClientIP.from_socket(socket))
       |> assign_form(changeset)}
    else
      {:ok,
       socket
       |> put_flash(:error, "Registration is currently disabled.")
       |> redirect(to: ~p"/users/log-in")}
    end
  end

  @impl true
  def handle_event("save", %{"user" => user_params}, socket) do
    cond do
      not Auth.self_registration_available?() ->
        {:noreply,
         socket
         |> put_flash(:error, "Registration is currently disabled.")
         |> push_navigate(to: ~p"/users/log-in")}

      email_unavailable?() ->
        {:noreply, assign(socket, :email_unavailable?, true)}

      Auth.magic_link_enabled?() ->
        with_registration_rate_limit(socket, user_params, fn ->
          register_with_magic_link(user_params, socket)
        end)

      Auth.require_email_confirmation?() ->
        with_registration_rate_limit(socket, user_params, fn ->
          register_with_password_confirmation(user_params, socket)
        end)

      true ->
        validate_for_immediate_sign_in(user_params, socket)
    end
  end

  def handle_event("validate", %{"user" => user_params}, socket) do
    changeset = registration_changeset(socket.assigns.password_mode?, user_params)
    {:noreply, assign_form(socket, Map.put(changeset, :action, :validate))}
  end

  defp email_unavailable? do
    (Auth.magic_link_enabled?() or Auth.require_email_confirmation?()) and not Mailer.enabled?()
  end

  defp registration_changeset(true, attrs) do
    Accounts.change_user_registration(%User{}, attrs,
      validate_unique: false,
      hash_password: false
    )
  end

  defp registration_changeset(false, attrs) do
    Accounts.change_user_email(%User{}, attrs, validate_unique: false)
  end

  defp with_registration_rate_limit(socket, user_params, on_allow) do
    email = user_params["email"]

    checks = [
      {:registration_ip, socket.assigns.client_ip},
      {:registration_email, if(is_binary(email), do: email |> String.trim() |> String.downcase())}
    ]

    case RateLimit.check_all(checks) do
      :ok ->
        on_allow.()

      {:deny, _retry_after_ms} ->
        changeset = registration_changeset(socket.assigns.password_mode?, user_params)

        {:noreply,
         socket
         |> put_flash(:error, "Too many registration attempts. Please try again later.")
         |> assign_form(changeset)}
    end
  end

  defp register_with_magic_link(user_params, socket) do
    case Accounts.register_user(user_params) do
      {:ok, user} ->
        {:ok, _} =
          Accounts.deliver_login_instructions(
            user,
            &url(~p"/users/log-in/#{&1}")
          )

        {:noreply,
         socket
         |> put_flash(
           :info,
           "An email was sent to #{user.email}, please access it to confirm your account."
         )
         |> push_navigate(to: ~p"/users/log-in")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign_form(socket, changeset)}
    end
  end

  defp register_with_password_confirmation(user_params, socket) do
    case Accounts.register_user_with_password(user_params) do
      {:ok, user} ->
        {:ok, _} =
          Accounts.deliver_email_confirmation_instructions(
            user,
            &url(~p"/users/confirm/#{&1}")
          )

        {:noreply,
         socket
         |> put_flash(
           :info,
           "Account created. Check your email to confirm your address before logging in."
         )
         |> push_navigate(to: ~p"/users/log-in")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign_form(socket, changeset)}
    end
  end

  defp validate_for_immediate_sign_in(user_params, socket) do
    case Accounts.change_user_registration(%User{}, user_params, hash_password: false) do
      %{valid?: true} = changeset ->
        {:noreply, socket |> assign(:trigger_submit, true) |> assign_form(changeset)}

      changeset ->
        {:noreply, assign_form(socket, Map.put(changeset, :action, :insert))}
    end
  end

  defp assign_form(socket, %Ecto.Changeset{} = changeset) do
    form = to_form(changeset, as: "user")
    assign(socket, form: form)
  end

  defp registration_slot(assigns) do
    ~H"""
    <%= for {position, {mod, fun}} <- Application.get_env(:goodbase_web,:registration_components, []), position == @position do %>
      {apply(mod, fun, [%{__changed__: nil, form: @form, current_scope: @current_scope}])}
    <% end %>
    """
  end
end
