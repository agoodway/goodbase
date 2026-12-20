defmodule GoodBaseWeb.ImpersonationController do
  @moduledoc """
  Starts and stops a browser session's impersonation
  (`GoodBase.Accounts.Impersonation`).

    * `POST /dashboard/accounts/:account_slug/impersonation` starts an
      `:account` impersonation of `user_id`, from the account's Users page.
    * `POST /admin/users/:id/impersonation` starts an `:installation`
      impersonation, from `/admin/users`.
    * `DELETE /impersonation` stops the session's impersonation of either
      kind. It acts for the real session, outside `/admin` and any account,
      so it works after the target lost access.

  Starting needs a login within the last 10 minutes. Starting and stopping
  broadcast `"disconnect"` on the session's `live_socket_id`, so open pages
  reconnect and remount with the session's new state.
  """
  use GoodBaseWeb, :controller

  alias GoodBase.{AccountContext, Accounts}
  alias GoodBase.Accounts.{Impersonation, Scope}

  @doc "Starts an `:account` impersonation of `user_id` in the account."
  def create(conn, params) do
    account = conn.assigns.current_account
    started_from = ~p"/dashboard/accounts/#{account.slug}/users"

    start(conn, conn.assigns.current_scope, params["user_id"], started_from, fn _row ->
      ~p"/dashboard/accounts/#{account.slug}"
    end)
  end

  @doc "Starts an `:installation` impersonation of the user `id`."
  def create_installation(conn, %{"id" => id}) do
    scope = Scope.for_user(conn.assigns.current_scope.user)
    start(conn, scope, id, ~p"/admin/users", fn _row -> ~p"/dashboard" end)
  end

  defp start(conn, scope, target_user_id, started_from, landing) do
    token_id = Accounts.session_token_id(get_session(conn, :user_token))

    case Impersonation.start(scope, target_user_id, session_token_id: token_id) do
      {:ok, row} ->
        email = Accounts.get_user!(row.target_user_id).email

        conn
        |> disconnect_live_views()
        |> put_flash(:info, "You're now acting as #{email}.")
        |> redirect(to: landing.(row))

      {:error, :stale_login} ->
        conn
        |> put_session(:user_return_to, started_from)
        |> put_flash(:error, "Log in again to impersonate a user.")
        |> redirect(to: ~p"/users/log-in")

      {:error, _reason} ->
        conn
        |> put_flash(:error, "You can't impersonate that user.")
        |> redirect(to: started_from)
    end
  end

  @doc "Stops the session's impersonation."
  def delete(conn, _params) do
    user = Scope.real_user(conn.assigns.current_scope)
    token_id = Accounts.session_token_id(get_session(conn, :user_token))
    {:ok, rows} = Impersonation.stop(user, token_id, :stopped)

    conn
    |> disconnect_live_views()
    |> put_flash(:info, "You're acting as yourself again.")
    |> redirect(to: return_path(user, rows))
  end

  defp return_path(%{superadmin: true}, [%{kind: :installation} | _]), do: ~p"/admin/users"

  defp return_path(user, [%{kind: :account, account_id: account_id} | _]) do
    case AccountContext.get_account_for_user(user, account_id) do
      {:ok, account} -> ~p"/dashboard/accounts/#{account.slug}"
      {:error, :not_found} -> ~p"/dashboard"
    end
  end

  defp return_path(_user, _rows), do: ~p"/dashboard"

  defp disconnect_live_views(conn) do
    if live_socket_id = get_session(conn, :live_socket_id) do
      GoodBaseWeb.Endpoint.broadcast(live_socket_id, "disconnect", %{})
    end

    conn
  end
end
