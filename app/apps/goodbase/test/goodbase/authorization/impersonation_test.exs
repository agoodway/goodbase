defmodule GoodBase.Authorization.ImpersonationTest do
  use GoodBase.DataCase, async: true

  import GoodBase.{AccountsFixtures, AuthorizationFixtures}

  alias GoodBase.{Accounts, Authorization}

  setup do
    account = account_fixture()
    [owner, other_owner, admin, member, restricted] = for _ <- 1..5, do: user_fixture()

    account_user_fixture(owner, account, :owner)
    account_user_fixture(other_owner, account, :owner)
    account_user_fixture(admin, account, :admin)
    member_au = account_user_fixture(member, account, :member)

    # Holds a permission Admin lacks, so Admin can't cover them.
    restricted_au = account_user_fixture(restricted, account, nil)
    :ok = assign_role(restricted_au, role_fixture(account, permissions: ["fixture:restricted"]))

    outsider = user_fixture()
    account_user_fixture(outsider, account_fixture(), :member)

    %{
      account: account,
      owner: owner,
      other_owner: other_owner,
      admin: admin,
      member: member,
      member_au: member_au,
      restricted: restricted,
      outsider: outsider
    }
  end

  defp scope(user, account), do: account_scope_fixture(user, account)

  describe "authorize_impersonation/2" do
    test "an Admin impersonates a Member", c do
      assert {:ok, %{target: target, target_user: target_user, impersonator: impersonator}} =
               Authorization.authorize_impersonation(scope(c.admin, c.account), c.member.id)

      assert target.id == c.member_au.id
      assert target_user.id == c.member.id
      assert impersonator.user_id == c.admin.id
    end

    test "a caller without the permission is forbidden for any id alike", c do
      member_scope = scope(c.member, c.account)

      for id <- [c.admin.id, c.outsider.id, Ecto.UUID.generate(), "not-a-uuid", nil] do
        assert Authorization.authorize_impersonation(member_scope, id) == {:error, :forbidden}
      end
    end

    test "an authorized caller gets not_found for themselves and outsiders", c do
      admin_scope = scope(c.admin, c.account)

      for id <- [c.admin.id, c.outsider.id, Ecto.UUID.generate(), "not-a-uuid"] do
        assert Authorization.authorize_impersonation(admin_scope, id) == {:error, :not_found}
      end
    end

    test "only an Owner impersonates an Owner", c do
      assert {:error, :forbidden} =
               Authorization.authorize_impersonation(scope(c.admin, c.account), c.owner.id)

      assert {:ok, _} =
               Authorization.authorize_impersonation(scope(c.owner, c.account), c.other_owner.id)
    end

    test "a target holding an uncovered permission is forbidden", c do
      assert {:error, :forbidden} =
               Authorization.authorize_impersonation(scope(c.admin, c.account), c.restricted.id)

      assert {:ok, _} =
               Authorization.authorize_impersonation(scope(c.owner, c.account), c.restricted.id)
    end

    test "an impersonating scope can't impersonate", c do
      admin_scope = %{
        scope(c.admin, c.account)
        | impersonator: %{
            kind: :account,
            user: c.owner,
            account_user: nil,
            impersonation_id: Ecto.UUID.generate(),
            expires_at: DateTime.utc_now()
          }
      }

      assert {:error, :forbidden} =
               Authorization.authorize_impersonation(admin_scope, c.member.id)
    end
  end

  test "impersonatable_user_ids/2 agrees with authorize_impersonation/2", c do
    ids = for key <- ~w(owner other_owner admin member restricted outsider)a, do: c[key].id

    for caller <- [c.owner, c.admin, c.member] do
      caller_scope = scope(caller, c.account)

      expected =
        for id <- ids,
            match?({:ok, _}, Authorization.authorize_impersonation(caller_scope, id)),
            into: MapSet.new(),
            do: id

      assert Authorization.impersonatable_user_ids(caller_scope, ids ++ ["junk", nil]) == expected
    end
  end

  describe "installation impersonation" do
    test "a superadmin impersonates any user who isn't a superadmin", c do
      operator = superadmin_fixture()
      other_operator = superadmin_fixture()

      assert {:ok, target} =
               Accounts.authorize_installation_impersonation(operator, c.outsider.id)

      assert target.id == c.outsider.id

      assert {:error, :forbidden} =
               Accounts.authorize_installation_impersonation(operator, other_operator.id)

      for id <- [operator.id, Ecto.UUID.generate(), "not-a-uuid"] do
        assert {:error, :not_found} = Accounts.authorize_installation_impersonation(operator, id)
      end
    end

    test "the superadmin flag is read from the database", c do
      operator = superadmin_fixture()
      {:ok, _} = Accounts.set_superadmin(operator, false)

      assert {:error, :forbidden} =
               Accounts.authorize_installation_impersonation(operator, c.member.id)

      assert {:error, :forbidden} =
               Accounts.authorize_installation_impersonation(c.admin, c.member.id)
    end

    test "impersonatable_user_ids/2 agrees with the single check", c do
      operator = superadmin_fixture()

      ids = [
        operator.id,
        superadmin_fixture().id,
        c.member.id,
        c.outsider.id,
        Ecto.UUID.generate()
      ]

      expected =
        for id <- ids,
            match?({:ok, _}, Accounts.authorize_installation_impersonation(operator, id)),
            into: MapSet.new(),
            do: id

      assert MapSet.size(expected) == 2
      assert Accounts.impersonatable_user_ids(operator, ids ++ ["junk"]) == expected
      assert Accounts.impersonatable_user_ids(c.admin, ids) == MapSet.new()
    end
  end
end
