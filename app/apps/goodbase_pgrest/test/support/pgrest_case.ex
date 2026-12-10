defmodule GoodBase.PgRest.Case do
  @moduledoc false

  use ExUnit.CaseTemplate

  alias GoodBase.Accounts
  alias GoodBase.AccountsFixtures
  alias GoodBase.AuthorizationFixtures
  alias GoodBase.PgRest.{Config, Policy, TestPermissions}

  alias GoodBase.PgRest.{
    TestEchoFunction,
    TestProject,
    TestPublicItem,
    TestTask,
    TestVariadicFunction
  }

  using do
    quote do
      use ExUnit.Case, async: false
      import Plug.Conn
      import Phoenix.ConnTest
      import GoodBase.PgRest.Case

      @endpoint GoodBaseWeb.Endpoint
    end
  end

  setup tags do
    GoodBase.DataCase.setup_sandbox(tags)

    prev_auth = Application.get_env(:goodbase, GoodBase.Authorization, [])
    prev_pre_parser = Application.get_env(:goodbase_web, :pre_parser_plugs, [])
    prev_pgrest = Application.get_all_env(:goodbase_pgrest)

    features = Keyword.get(prev_auth, :features, [])

    unless TestPermissions in features do
      Application.put_env(
        :goodbase,
        GoodBase.Authorization,
        Keyword.put(prev_auth, :features, features ++ [TestPermissions])
      )
    end

    on_exit(fn ->
      Config.clear!()
      restore_pgrest_env(prev_pgrest)
      Application.put_env(:goodbase, GoodBase.Authorization, prev_auth)
      Application.put_env(:goodbase_web, :pre_parser_plugs, prev_pre_parser)
    end)

    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc "Enables PgRest with the test resources, starts an isolated registry, and wires the endpoint plug."
  def enable_pgrest!(overrides \\ []) do
    registry_name = :"pgrest_test_registry_#{System.unique_integer([:positive])}"

    base = [
      enabled: true,
      mount_path: "/rest/v1",
      registry: registry_name,
      modules: [TestProject, TestTask, TestPublicItem],
      functions: [TestEchoFunction, TestVariadicFunction]
    ]

    opts = Keyword.merge(base, overrides)

    Enum.each(opts, fn {k, v} -> Application.put_env(:goodbase_pgrest, k, v) end)

    pre_parser = Application.get_env(:goodbase_web, :pre_parser_plugs, [])

    Application.put_env(
      :goodbase_web,
      :pre_parser_plugs,
      Keyword.put(pre_parser, :pgrest, {GoodBase.PgRestWeb.Plug, []})
    )

    Config.validate!()
    Policy.validate!()
    Config.refresh!()

    registry_opts = Config.registry_opts()
    ExUnit.Callbacks.start_supervised!({PgRest.Registry, registry_opts})

    # If the registry introspected functions inside a shared sandbox transaction,
    # PgRest.Catalog.with_empty_search_path/3 set local search_path = '' on the
    # sandbox savepoint; restore it for subsequent Ecto queries in this test.
    if Keyword.get(registry_opts, :introspect) != nil do
      GoodBase.Repo.query!("SELECT set_config('search_path', '\"$user\", public', true)")
    end

    registry_name
  end

  @doc "Creates an account, user, membership with `role` or `permissions`, and an API key."
  def api_key_fixture(opts \\ []) do
    account = Keyword.get_lazy(opts, :account, &AccountsFixtures.account_fixture/0)
    user = Keyword.get_lazy(opts, :user, &AccountsFixtures.user_fixture/0)
    scopes = Keyword.get(opts, :scopes, ["api:read", "api:write"])

    account_user =
      case Keyword.fetch(opts, :permissions) do
        {:ok, permissions} ->
          au = AccountsFixtures.account_user_fixture(user, account, nil)
          role = AuthorizationFixtures.role_fixture(account, permissions: permissions)
          :ok = AuthorizationFixtures.assign_role(au, role)
          au

        :error ->
          role = Keyword.get(opts, :role, :admin)
          AccountsFixtures.account_user_fixture(user, account, role)
      end

    {:ok, {api_key, raw_token}} =
      Accounts.create_api_key(account_user, %{
        name: "Key #{System.unique_integer([:positive])}",
        scopes: scopes,
        expires_at: Keyword.get(opts, :expires_at)
      })

    %{
      account: account,
      user: user,
      account_user: account_user,
      api_key: api_key,
      token: raw_token
    }
  end

  defp restore_pgrest_env(prev) do
    for {k, _v} <- Application.get_all_env(:goodbase_pgrest) do
      Application.delete_env(:goodbase_pgrest, k)
    end

    for {k, v} <- prev do
      Application.put_env(:goodbase_pgrest, k, v)
    end
  end
end
