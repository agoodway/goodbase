defmodule GoodBase.Accounts.ScopeLoaderTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  alias GoodBase.{Accounts, Authorization, TestEnv}
  alias GoodBase.Accounts.{Scope, ScopeLoader}

  def load_scope(scope, context),
    do: Scope.put_assign(scope, :contexts, Scope.get_assign(scope, :contexts, []) ++ [context])

  test "composes extras first, preserves context and rejects invalid loaders" do
    TestEnv.put_env_on_exit(:goodbase, :extra_scope_loaders, test: __MODULE__, disabled: false)
    scope = user_scope_fixture()
    assert scope.assigns == %{contexts: [:user]}
    account = account_fixture()
    account_user_fixture(scope.user, account)
    assert {:ok, loaded} = Authorization.load_scope(scope, account)

    assert %{contexts: [:user, :account, :api, :mcp], custom: true} =
             (loaded
              |> Scope.apply_loaders(:api)
              |> Scope.apply_loaders(:mcp)
              |> Scope.merge_assigns(%{custom: true})).assigns

    refute Scope.get_assign(scope, :custom, false)
    TestEnv.put_env_on_exit(:goodbase, Accounts, scope_loaders: [String])
    assert_raise ArgumentError, &ScopeLoader.validate!/0
  end
end
