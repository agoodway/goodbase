defmodule GoodBaseWeb.Plugs.ApiAuth do
  @moduledoc """
  API key authentication for JSON requests.

      plug GoodBaseWeb.Plugs.ApiAuth, :require_api_auth

  Reads `Authorization: Bearer <key>`. The key must be active and unexpired,
  its user confirmed, and its account active; anything else answers 401. A
  member whose roles no longer hold `api_keys:use` gets 403, as a member
  without `mcp:connect` is refused over MCP. On success it assigns:

    * `:current_api_key` - the `GoodBase.Accounts.ApiKey`
    * `:current_account_user`, `:current_user`, `:current_account` - whom the
      key acts as, and where
    * `:current_scope` - the same scope a signed-in page has, with the
      member's permissions, for `GoodBase.Authorization.can?/2`

  Authentication only. What a key may do is decided per action by
  `GoodBaseWeb.ApiAccess`: the key's scopes, then the member's permissions.
  """
  import Plug.Conn
  import Phoenix.Controller, only: [put_view: 2, render: 2]

  alias GoodBase.Accounts
  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization

  @behaviour Plug

  @impl Plug
  def init(:require_api_auth = mode), do: mode

  @impl Plug
  def call(conn, :require_api_auth) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, api_key} <- Accounts.verify_api_token(token),
         %{user: user, account: account} = account_user = api_key.account_user,
         true <- not is_nil(user.confirmed_at),
         true <- account.status == :active,
         {:ok, scope} <- Authorization.load_scope(Scope.for_user(user), account),
         {:permitted, true} <- {:permitted, Authorization.can?(scope, "api_keys:use")} do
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

  defp error(conn, status, template) do
    conn
    |> put_status(status)
    |> put_view(json: GoodBaseWeb.ErrorJSON)
    |> render(template)
    |> halt()
  end
end
