defmodule GoodBaseWeb.UserSessionController do
  @moduledoc """
  Creates and destroys user sessions for the log-in LiveViews.
  """
  use GoodBaseWeb, :controller

  alias GoodBase.Accounts
  alias GoodBaseWeb.UserAuth

  plug GoodBaseWeb.Plugs.RateLimit, [bucket: :login_ip, by: :ip] when action in [:create]

  plug GoodBaseWeb.Plugs.RateLimit,
       [bucket: :login_email, by: {__MODULE__, :login_email_key}] when action in [:create]

  @doc """
  Extracts a normalized email key for password login rate limiting, or `nil`
  for magic-link token submissions.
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
  Logs the user in from a magic-link token or an email and password.
  """
  def create(conn, %{"_action" => "confirmed"} = params) do
    create(conn, params, "User confirmed successfully.")
  end

  def create(conn, params) do
    create(conn, params, "Welcome back!")
  end

  # magic link login
  defp create(conn, %{"user" => %{"token" => token} = user_params}, info) do
    case Accounts.login_user_by_magic_link(token) do
      {:ok, {user, tokens_to_disconnect}} ->
        UserAuth.disconnect_sessions(tokens_to_disconnect)

        conn
        |> put_flash(:info, info)
        |> UserAuth.log_in_user(user, user_params)

      _ ->
        conn
        |> put_flash(:error, "The link is invalid or it has expired.")
        |> redirect(to: ~p"/users/log-in")
    end
  end

  # email + password login
  defp create(conn, %{"user" => user_params}, info) do
    %{"email" => email, "password" => password} = user_params

    if user = Accounts.get_user_by_email_and_password(email, password) do
      conn
      |> put_flash(:info, info)
      |> UserAuth.log_in_user(user, user_params)
    else
      # In order to prevent user enumeration attacks, don't disclose whether the email is registered.
      conn
      |> put_flash(:error, "Invalid email or password")
      |> put_flash(:email, String.slice(email, 0, 160))
      |> redirect(to: ~p"/users/log-in")
    end
  end

  @doc """
  Updates the password, then logs the user in again with a fresh session.
  """
  def update_password(conn, %{"user" => user_params} = params) do
    user = conn.assigns.current_scope.user
    true = Accounts.sudo_mode?(user)
    {:ok, {_user, expired_tokens}} = Accounts.update_user_password(user, user_params)

    # disconnect all existing LiveViews with old sessions
    UserAuth.disconnect_sessions(expired_tokens)

    conn
    |> put_session(:user_return_to, ~p"/users/settings")
    |> create(params, "Password updated successfully!")
  end

  @doc """
  Logs the user out.
  """
  def delete(conn, _params) do
    conn
    |> put_flash(:info, "Logged out successfully.")
    |> UserAuth.log_out_user()
  end
end
