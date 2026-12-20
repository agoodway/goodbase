defmodule GoodBase.WebhooksWebCase do
  @moduledoc """
  Sets `WebhooksTestWeb.Router` and `WebhooksTestWeb.ApiRouter` as the product's routers for one test module
  (not async: they are application config) and restores the old ones.
  """
  use ExUnit.CaseTemplate

  alias OpenApiSpex.Plug.Cache

  using do
    quote do
      use GoodBaseWeb.ConnCase, async: false

      import GoodBase.AccountsFixtures
      import GoodBase.WebhooksFixtures
      import Phoenix.LiveViewTest

      setup do
        GoodBase.WebhooksWebCase.put_routers()
        :ok
      end
    end
  end

  @doc "Names the test routers in config until the test exits."
  @spec put_routers() :: :ok
  def put_routers do
    previous =
      for key <- [:browser_router, :api_router],
          do: {key, Application.fetch_env(:goodbase_web, key)}

    ExUnit.Callbacks.on_exit(fn ->
      Enum.each(previous, &restore_router/1)
      erase_cached_spec()
    end)

    Application.put_env(:goodbase_web, :browser_router, WebhooksTestWeb.Router)
    Application.put_env(:goodbase_web, :api_router, WebhooksTestWeb.ApiRouter)
    erase_cached_spec()
    :ok
  end

  defp restore_router({key, {:ok, router}}),
    do: Application.put_env(:goodbase_web, key, router)

  defp restore_router({key, :error}), do: Application.delete_env(:goodbase_web, key)

  # `PutApiSpec` caches the spec on first use, so changing the router must clear it.
  defp erase_cached_spec, do: Cache.adapter().erase(GoodBaseWeb.ApiSpec)

  @doc """
  An OAuth sign-in with `scopes` of a new member of `account` holding
  `permissions`, as `{token, account slug}` for `api/2`.
  """
  @spec member_token(GoodBase.Accounts.Account.t(), [String.t()], [String.t()]) ::
          {String.t(), String.t()}
  def member_token(account, permissions, scopes) do
    user = GoodBase.AccountsFixtures.user_fixture()
    account_user = GoodBase.AccountsFixtures.account_user_fixture(user, account, nil)

    role = GoodBase.AuthorizationFixtures.role_fixture(account, permissions: permissions)
    :ok = GoodBase.AuthorizationFixtures.assign_role(account_user, role)

    {GoodBase.AccountsFixtures.oauth_access_token_fixture(user, scopes: scopes), account.slug}
  end

  @doc """
  `conn` as a JSON API request with a service account or admin API key, or with
  a person's `{token, account slug}`.
  """
  @spec api(Plug.Conn.t(), String.t() | {String.t(), String.t()}) :: Plug.Conn.t()
  def api(conn, {token, slug}),
    do: conn |> api(token) |> Plug.Conn.put_req_header("x-goodbase-account", slug)

  def api(conn, token) do
    conn
    |> Plug.Conn.put_req_header("accept", "application/json")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
  end
end
