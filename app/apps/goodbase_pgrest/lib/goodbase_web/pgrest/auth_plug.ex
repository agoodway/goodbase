defmodule GoodBase.PgRestWeb.AuthPlug do
  @moduledoc """
  Goodbase API key authentication plug for PgRest requests.

  Validates `Authorization: Bearer <key>` against `GoodBase.Accounts` and
  `GoodBase.Authorization` (same rules as `GoodBaseWeb.Plugs.ApiAuth`) and
  answers failures with PostgREST-shaped JSON errors via
  `GoodBase.PgRestWeb.Error`:

    * missing `Authorization` header -> `401 PGRST302`
    * malformed, invalid, revoked, or expired key (or unconfirmed user /
      inactive account) -> `401 PGRST301`
    * member lacking `api_keys:use` -> `403 42501`
  """

  @behaviour Plug

  import Plug.Conn

  alias GoodBase.Accounts
  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.PgRestWeb.Error

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case get_req_header(conn, "authorization") do
      [] ->
        Error.token_required(conn)

      ["Bearer " <> token] ->
        authenticate_token(conn, token)

      _other ->
        Error.invalid_token(conn)
    end
  end

  defp authenticate_token(conn, token) do
    with {:ok, api_key} <- Accounts.verify_api_token(token),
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
      {:permitted, false} -> Error.forbidden(conn)
      _unauthorized -> Error.invalid_token(conn)
    end
  end
end
