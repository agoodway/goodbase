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
  An API token for a new member of `account` holding `permissions` (plus
  `api_keys:use`), with key `scopes`.
  """
  @spec api_token(GoodBase.Accounts.Account.t(), [String.t()], [String.t()]) :: String.t()
  def api_token(account, permissions, scopes) do
    user = GoodBase.AccountsFixtures.user_fixture()
    account_user = GoodBase.AccountsFixtures.account_user_fixture(user, account, nil)

    role =
      GoodBase.AuthorizationFixtures.role_fixture(account,
        permissions: ["api_keys:use" | permissions]
      )

    :ok = GoodBase.AuthorizationFixtures.assign_role(account_user, role)

    {:ok, {_key, token}} =
      GoodBase.Accounts.create_api_key(account_user, %{name: "Key", scopes: scopes})

    token
  end
end
