defmodule GoodBaseWeb.UserSessionController do
  @moduledoc """
  Creates and destroys user sessions for the log-in and registration LiveViews.
  """
  use GoodBaseWeb, :controller

  alias GoodBase.Accounts
  alias GoodBase.Auth
  alias GoodBaseWeb.UserAuth

  plug GoodBaseWeb.Plugs.RateLimit, [bucket: :login_ip, by: :ip] when action in [:create]

  plug GoodBaseWeb.Plugs.RateLimit,
       [bucket: :login_email, by: {__MODULE__, :login_email_key}] when action in [:create]

  plug GoodBaseWeb.Plugs.RateLimit,
       [bucket: :registration_ip, by: :ip] when action in [:register]

  plug GoodBaseWeb.Plugs.RateLimit,
       [bucket: :registration_email, by: {__MODULE__, :login_email_key}]
       when action in [:register]

  @doc """
  Extracts a normalized email key for password login and registration rate
  limiting, or `nil` for magic-link token submissions.
  """
  @spec login_email_key(Plug.Conn.t()) :: String.t() | nil
  def login_email_key(%Plug.Conn{params: %{"user" => %{"email" => email}}})
      when is_binary(email) do
    case String.trim(email) do
      "" -> nil
      trimmed -> String.downcase(trimmed)
    end
  end

  def login_email_key(_conn), do: nil

  @doc """
  Registers a new user with email and password and immediately signs them in.

  Only active when self-registration is enabled, magic-link login is disabled,
  and email confirmation is not required before login.
  """
  @spec register(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def register(conn, params) do
    cond do
      match?(%{current_scope: %{user: user}} when not is_nil(user), conn.assigns) ->
        redirect(conn, to: UserAuth.signed_in_path(conn))

      not Auth.self_registration_available?() ->
        conn
        |> put_flash(:error, "Registration is currently disabled.")
        |> redirect(to: ~p"/users/log-in")

      Auth.magic_link_enabled?() or Auth.require_email_confirmation?() ->
        redirect(conn, to: ~p"/users/register")

      true ->
        do_register(conn, Map.get(params, "user", %{}))
    end
  end

  defp do_register(conn, user_params) when is_map(user_params) do
    case Accounts.register_user_with_password(user_params) do
      {:ok, user} ->
        Accounts.deliver_email_confirmation_instructions(
          user,
          &url(~p"/users/confirm/#{&1}")
        )

        conn
        |> put_flash(:info, "Account created successfully.")
        |> UserAuth.log_in_user(user, user_params)

      {:error, _changeset} ->
        conn
        |> put_flash(:error, "Could not create account. Please check your details and try again.")
        |> redirect(to: ~p"/users/register")
    end
  end

  @doc """
  Logs the user in from a magic-link token or an email and password.
  """
  @spec create(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def create(conn, %{"_action" => "confirmed"} = params) do
    create(conn, params, "User confirmed successfully.")
  end

  def create(conn, params) do
    create(conn, params, "Welcome back!")
  end

  # magic link login
  defp create(conn, %{"user" => %{"token" => token} = user_params}, info) do
    if Auth.magic_link_enabled?() do
      with true <- is_binary(token),
           {:ok, {user, tokens_to_disconnect}} <- Accounts.login_user_by_magic_link(token) do
        UserAuth.disconnect_sessions(tokens_to_disconnect)

        conn
        |> put_flash(:info, info)
        |> UserAuth.log_in_user(user, user_params)
      else
        _ ->
          conn
          |> put_flash(:error, "The link is invalid or it has expired.")
          |> redirect(to: ~p"/users/log-in")
      end
    else
      conn
      |> put_flash(:error, "Email link login is currently disabled.")
      |> redirect(to: ~p"/users/log-in")
    end
  end

  # email + password login
  defp create(conn, params, info) do
    if Auth.password_enabled?() do
      login_with_password(conn, params["user"], info)
    else
      conn
      |> put_flash(:error, "Password login is currently disabled.")
      |> redirect(to: ~p"/users/log-in")
    end
  end

  defp login_with_password(conn, %{"email" => email, "password" => password} = user_params, info)
       when is_binary(email) and is_binary(password) do
    case Accounts.get_user_by_email_and_password(email, password) do
      %Accounts.User{confirmed_at: nil} = user ->
        handle_unconfirmed_password_login(conn, user, email, user_params, info)

      %Accounts.User{} = user ->
        conn
        |> put_flash(:info, info)
        |> UserAuth.log_in_user(user, user_params)

      nil ->
        # In order to prevent user enumeration attacks, don't disclose whether the email is registered.
        conn
        |> put_flash(:email, String.slice(email, 0, 160))
        |> invalid_credentials()
    end
  end

  defp login_with_password(conn, _user_params, _info), do: invalid_credentials(conn)

  defp invalid_credentials(conn) do
    conn
    |> put_flash(:error, "Invalid email or password")
    |> redirect(to: ~p"/users/log-in")
  end

  defp handle_unconfirmed_password_login(conn, user, email, user_params, info) do
    if Auth.require_email_confirmation?() do
      conn
      |> put_flash(:error, "You must confirm your email address before logging in.")
      |> put_flash(:email, String.slice(email, 0, 160))
      |> put_flash(:unconfirmed_email, String.slice(email, 0, 160))
      |> redirect(to: ~p"/users/log-in")
    else
      conn
      |> put_flash(:info, info)
      |> UserAuth.log_in_user(user, user_params)
    end
  end

  @doc """
  Updates the password, then logs the user in again with a fresh session.
  """
  @spec update_password(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def update_password(conn, %{"user" => user_params}) do
    if Auth.password_enabled?() do
      user = conn.assigns.current_scope.user
      true = Accounts.sudo_mode?(user)
      {:ok, {updated_user, expired_tokens}} = Accounts.update_user_password(user, user_params)

      # disconnect all existing LiveViews with old sessions
      UserAuth.disconnect_sessions(expired_tokens)

      conn
      |> put_session(:user_return_to, ~p"/users/settings")
      |> put_flash(:info, "Password updated successfully!")
      |> UserAuth.log_in_user(updated_user, user_params)
    else
      conn
      |> put_flash(:error, "Password login is currently disabled.")
      |> redirect(to: ~p"/users/settings")
    end
  end

  @doc """
  Logs the user out.
  """
  @spec delete(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def delete(conn, _params) do
    conn
    |> put_flash(:info, "Logged out successfully.")
    |> UserAuth.log_out_user()
  end
end
