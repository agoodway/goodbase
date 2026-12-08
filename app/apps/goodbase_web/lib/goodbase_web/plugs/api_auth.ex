defmodule GoodBaseWeb.Plugs.ApiAuth do
  @moduledoc """
  API key authentication for JSON requests.

      plug GoodBaseWeb.Plugs.ApiAuth, :require_api_auth
      plug GoodBaseWeb.Plugs.ApiAuth, :require_write_access

  `:require_api_auth` reads `Authorization: Bearer <key>`. The key must be
  active and unexpired, its user confirmed, and its account active; anything
  else answers 401. A member whose roles no longer hold `api_keys:manage`
  gets 403. On success it assigns:

    * `:current_api_key` - the `GoodBase.Accounts.ApiKey`
    * `:current_account_user`, `:current_user`, `:current_account` - whom the
      key acts as, and where
    * `:current_scope` - the same scope a signed-in page has, with the
      member's permissions, for `GoodBase.Authorization.can?/2`

  `:require_write_access` runs after it and answers 403 unless the key is a
  private (`sk_`) one.

  A key's type limits the key; the member's permissions still apply. An
  action that needs a permission checks `current_scope` as a page would.
  """
  import Plug.Conn
  import Phoenix.Controller, only: [put_view: 2, render: 2]

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{ApiKey, Scope}
  alias GoodBase.Authorization

  @behaviour Plug

  @impl Plug
  def init(mode) when mode in [:require_api_auth, :require_write_access], do: mode

  @impl Plug
  def call(conn, :require_api_auth) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, api_key} <- Accounts.verify_api_token(token),
         %{user: user, account: account} = account_user = api_key.account_user,
         true <- not is_nil(user.confirmed_at),
         true <- account.status == :active,
         {:ok, scope} <- Authorization.load_scope(Scope.for_user(user), account),
         {:permitted, true} <- {:permitted, Authorization.can?(scope, "api_keys:manage")} do
      Accounts.touch_api_key(api_key)

      conn
      |> assign(:current_api_key, api_key)
      |> assign(:current_account_user, account_user)
      |> assign(:current_user, user)
      |> assign(:current_account, account)
      |> assign(:current_scope, scope)
    else
      {:permitted, false} -> error(conn, :forbidden, :"403")
      _ -> error(conn, :unauthorized, :"401")
    end
  end

  def call(conn, :require_write_access) do
    if ApiKey.can_write?(conn.assigns[:current_api_key]),
      do: conn,
      else: error(conn, :forbidden, :"403")
  end

  defp error(conn, status, template) do
    conn
    |> put_status(status)
    |> put_view(json: GoodBaseWeb.ErrorJSON)
    |> render(template)
    |> halt()
  end
end
