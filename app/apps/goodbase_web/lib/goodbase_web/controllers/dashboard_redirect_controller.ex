defmodule GoodBaseWeb.DashboardRedirectController do
  @moduledoc """
  Sends `/dashboard` to the user's default account dashboard.
  """
  use GoodBaseWeb, :controller

  alias GoodBase.AccountContext

  @doc """
  Redirects to the last visited account, or the user's first account.
  """
  def index(conn, _params) do
    user = conn.assigns.current_scope.user

    case AccountContext.get_default_account(user, get_session(conn)) do
      {:ok, account} ->
        redirect(conn, to: ~p"/dashboard/accounts/#{account.slug}")

      {:error, :no_accounts} ->
        conn
        |> put_flash(:error, "You don't have access to any accounts. Please contact support.")
        |> redirect(to: GoodBaseWeb.AuthRedirects.path(conn, :no_accounts))
    end
  end
end
