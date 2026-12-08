defmodule GoodBase.AccountsSuperadminTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Scope, User}

  test "users are not superadmins by default" do
    refute user_fixture().superadmin
  end

  test "set_superadmin/2 sets and clears the flag" do
    user = user_fixture()
    assert {:ok, %{superadmin: true}} = Accounts.set_superadmin(user, true)
    assert {:ok, %{superadmin: false}} = Accounts.set_superadmin(user, false)
  end

  test "no form changeset casts superadmin" do
    user = user_fixture()

    for changeset <- [
          User.email_changeset(user, %{"superadmin" => true}),
          User.password_changeset(user, %{"superadmin" => true})
        ] do
      refute Map.has_key?(changeset.changes, :superadmin)
    end
  end

  test "Scope.superadmin?/1" do
    assert Scope.superadmin?(Scope.for_user(superadmin_fixture()))
    refute Scope.superadmin?(Scope.for_user(user_fixture()))
    refute Scope.superadmin?(nil)
  end
end
