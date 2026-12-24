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

  describe "create_first_superadmin/2" do
    test "creates a confirmed superadmin who owns the named account" do
      assert {:ok, user} = Accounts.create_first_superadmin("first@example.com", "Acme Inc")
      assert user.superadmin and user.confirmed_at

      assert [%{account: %{name: "Acme Inc"}, roles: [%{name: "Owner"}]}] =
               Accounts.list_user_memberships(user)
    end

    test "never elevates sessions belonging to an unconfirmed sign-up" do
      squatted = unconfirmed_user_fixture()

      squatted =
        squatted |> User.password_changeset(%{password: valid_user_password()}) |> Repo.update!()

      session = Accounts.generate_user_session_token(squatted)

      assert {:error, :unconfirmed_user} =
               Accounts.create_first_superadmin(squatted.email, "Acme Inc")

      assert {%{superadmin: false, confirmed_at: nil}, _} =
               Accounts.get_user_by_session_token(session)

      late_session = Accounts.generate_user_session_token(squatted)
      assert {%{superadmin: false}, _} = Accounts.get_user_by_session_token(late_session)

      assert {:ok, %{superadmin: true}} =
               Accounts.create_first_superadmin("other@example.com", "Acme Inc")
    end

    test "keeps a confirmed user's password and existing account" do
      user = set_password(user_fixture())
      account = account_fixture()
      account_user_fixture(user, account, :member)

      assert {:ok, _} = Accounts.create_first_superadmin(user.email, "Acme Inc")
      assert Accounts.get_user_by_email_and_password(user.email, valid_user_password())
      assert [%{id: id}] = Accounts.list_user_accounts(user)
      assert id == account.id
    end

    test "repeats for the same superadmin and refuses anyone else" do
      {:ok, first} = Accounts.create_first_superadmin("first@example.com", "Acme Inc")
      assert {:ok, %{id: id}} = Accounts.create_first_superadmin("first@example.com", "Other")
      assert id == first.id
      assert [%{name: "Acme Inc"}] = Accounts.list_user_accounts(first)

      other = user_fixture()
      assert {:error, :superadmin_exists} = Accounts.create_first_superadmin(other.email, "Other")

      assert {:error, :superadmin_exists} =
               Accounts.create_first_superadmin("new@example.com", "Other")

      refute Accounts.get_user!(other.id).superadmin
      refute Accounts.get_user_by_email("new@example.com")
    end

    test "leaves no user behind when the account cannot be created" do
      taken = account_fixture()

      assert {:error, %Ecto.Changeset{}} =
               Accounts.create_first_superadmin("first@example.com", taken.name)

      refute Accounts.get_user_by_email("first@example.com")
    end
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

  test "search_users/2 matches emails case-insensitively and counts accounts" do
    tag = "find#{System.unique_integer([:positive])}"
    alice = user_fixture(%{email: "alice.#{tag}@example.com"})
    bob = user_fixture(%{email: "BOB.#{tag}@example.com"})
    _percent = user_fixture(%{email: "per%cent.#{tag}x@example.com"})
    account_user_fixture(alice, account_fixture(), :member)
    account_user_fixture(alice, account_fixture(), :member)

    assert [%{user: %{id: a}, account_count: 2}, %{user: %{id: b}, account_count: 0}] =
             Accounts.search_users(String.upcase(tag) <> "@", [])

    assert {a, b} == {alice.id, bob.id}
    assert [] = Accounts.search_users("%.#{tag}@", [])
    assert [_] = Accounts.search_users("%cent", [])
    assert length(Accounts.search_users(tag, limit: 1)) == 1
  end

  test "an impersonating scope names the target and is never a superadmin" do
    operator = superadmin_fixture()
    target = user_fixture()

    impersonator = %{
      kind: :installation,
      user: operator,
      account_user: nil,
      impersonation_id: Ecto.UUID.generate(),
      expires_at: DateTime.utc_now()
    }

    scope = Scope.impersonate(Scope.for_user(operator), target, impersonator)

    assert scope.user.id == target.id
    assert Scope.real_user(scope).id == operator.id
    assert Scope.impersonating?(scope)
    refute Scope.superadmin?(scope)

    refute Scope.impersonating?(Scope.for_user(operator))
    assert Scope.real_user(Scope.for_user(operator)).id == operator.id
    assert Scope.real_user(nil) == nil
  end
end
