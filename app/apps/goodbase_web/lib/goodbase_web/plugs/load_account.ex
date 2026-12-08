defmodule GoodBaseWeb.Plugs.LoadAccount do
  @moduledoc """
  Assigns `current_account` from the `account_slug` path param, replaces
  `current_scope` with the scope loaded for that account (its membership and
  permissions), and remembers the account in the session as the user's last
  visited one.

  Run it after `:require_authenticated_user`. A user who is not a member of
  the account is redirected to `/dashboard`.
  """
  use GoodBaseWeb, :verified_routes

  import Plug.Conn

  alias GoodBase.AccountContext
  alias GoodBase.Authorization

  @doc false
  def init(opts), do: opts

  @doc false
  def call(conn, _opts) do
    user = conn.assigns.current_scope.user

    case AccountContext.get_account_for_user_by_slug(user, conn.params["account_slug"]) do
      {:ok, account} ->
        case Authorization.load_scope(conn.assigns.current_scope, account) do
          {:ok, scope} ->
            conn
            |> assign(:current_scope, scope)
            |> assign(:current_account, account)
            |> put_session(:last_account_id, account.id)

          {:error, :unauthorized} ->
            not_found(conn)
        end

      {:error, :not_found} ->
        not_found(conn)
    end
  end

  defp not_found(conn) do
    conn
    |> Phoenix.Controller.put_flash(:error, "Unable to access this account.")
    |> Phoenix.Controller.redirect(to: ~p"/dashboard")
    |> halt()
  end
end
