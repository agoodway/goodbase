defmodule GoodBaseWeb.Plugs.LoadAccount do
  @moduledoc """
  Assigns `current_account` from the `account_slug` path param, replaces
  `current_scope` with the scope loaded for that account (its membership and
  permissions), and remembers the account in the session as the user's last
  visited one.

  Run it after `:require_authenticated_user`. A user who is not a member of
  the account is redirected to `/dashboard`.

  The session's `:account` impersonation of this account
  (`GoodBase.Accounts.Impersonation`) makes the scope act as its target here;
  in other accounts the real user acts. During an `:installation`
  impersonation the visited account isn't remembered, so the target's visits
  don't move the impersonator's default account.
  """
  use GoodBaseWeb, :verified_routes

  import Plug.Conn

  alias GoodBase.AccountContext
  alias GoodBaseWeb.{Impersonating, UserAuth}

  @doc false
  def init(opts), do: opts

  @doc false
  def call(conn, _opts) do
    scope = conn.assigns.current_scope
    slug = conn.params["account_slug"]

    with {:ok, account} <-
           AccountContext.get_account_for_user_by_slug(Impersonating.base_scope(scope).user, slug),
         {:ok, scope, ended} <-
           Impersonating.load_account(scope, conn.assigns[:impersonation], account) do
      conn
      |> assign(:current_scope, scope)
      |> assign(:current_account, account)
      |> remember_account(scope, account)
      |> UserAuth.put_ended_flash(ended)
    else
      {:error, _reason} -> not_found(conn)
    end
  end

  defp remember_account(conn, %{impersonator: %{kind: :installation}}, _account), do: conn

  defp remember_account(conn, _scope, account),
    do: put_session(conn, :last_account_id, account.id)

  defp not_found(conn) do
    conn
    |> Phoenix.Controller.put_flash(:error, "Unable to access this account.")
    |> Phoenix.Controller.redirect(to: ~p"/dashboard")
    |> halt()
  end
end
