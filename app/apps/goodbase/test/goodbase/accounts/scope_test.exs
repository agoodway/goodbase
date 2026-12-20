defmodule GoodBase.Accounts.ScopeTest do
  use ExUnit.Case, async: true

  alias GoodBase.Accounts.{Account, AccountUser, AdminApiKey, Scope, ServiceAccount, User}

  @credential %{kind: :api_key, id: "c", oauth_client_id: nil, scopes: ["api:read"]}

  defp service(attrs \\ %{}) do
    Map.merge(
      %Scope{
        account: %Account{id: "a"},
        service_account: %ServiceAccount{id: "s", account_id: "a", generation: 3},
        service_credential: @credential
      },
      attrs
    )
  end

  test "a service account with a credential is its own principal" do
    scope = service()
    assert Scope.principal(scope) == {:service_account, "s", 3}
    assert Scope.external_service?(scope)
    refute Scope.internal?(scope)
    assert Scope.real_user(scope) == nil
    refute Scope.superadmin?(scope)
  end

  test "an execution mixed with a credential is invalid" do
    scope = service(%{execution: %{ref: {:test, "job"}, key: "k"}})
    assert Scope.principal(scope) == :invalid
    refute Scope.external_service?(scope)
    assert Scope.internal?(scope)
  end

  test "a service account bound to nothing is invalid" do
    scope = service(%{service_credential: nil})
    assert Scope.principal(scope) == :invalid
    refute Scope.external_service?(scope)
    assert Scope.internal?(scope)
  end

  test "a credential with a person, a membership, an admin key or no service is invalid" do
    for attrs <- [
          %{service_account: nil},
          %{user: %User{id: "u"}},
          %{user: %User{id: "u"}, service_account: nil},
          %{account_user: %AccountUser{id: "m", account_id: "a"}},
          %{admin_api_key: %{id: "k", cross_account: true}},
          %{impersonator: %{}},
          %{owner?: true},
          %{service_account: %ServiceAccount{id: "s", account_id: "other"}}
        ] do
      scope = service(attrs)

      assert Scope.principal(scope) == :invalid,
             "expected #{inspect(Map.keys(attrs))} to be invalid"
    end

    refute Scope.external_service?(service(%{user: %User{id: "u"}}))
    refute Scope.external_service?(nil)
  end

  test "a superadmin or admin key mixed with a credential holds neither power" do
    user = %User{id: "u", superadmin: true}
    key = Scope.for_admin_api_key(user, %AdminApiKey{id: "k", cross_account: true})

    assert Scope.superadmin?(%Scope{user: user})
    refute Scope.superadmin?(%Scope{user: user, service_credential: @credential})
    assert Scope.admin_api_key?(key)
    refute Scope.admin_api_key?(%{key | service_credential: @credential})
  end

  test "a person's scope is neither internal nor an external service" do
    scope = %Scope{user: %User{id: "u"}}
    refute Scope.internal?(scope)
    refute Scope.external_service?(scope)
  end

  test "an admin key scope names its key" do
    user = %User{id: "u", superadmin: true}
    scope = Scope.for_admin_api_key(user, %AdminApiKey{id: "k", cross_account: true})
    assert scope.admin_api_key == %{id: "k", cross_account: true}
    assert Scope.principal(scope) == {:admin_api_key, "k"}
  end
end
