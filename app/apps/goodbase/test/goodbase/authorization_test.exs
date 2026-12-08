defmodule GoodBase.AuthorizationTest do
  use GoodBase.DataCase, async: true

  import GoodBase.{AccountsFixtures, AuthorizationFixtures}

  alias GoodBase.Accounts.{AccountUser, Scope}
  alias GoodBase.Authorization
  alias GoodBase.Authorization.{AccountUserRole, Catalog, Role, RolePermission}

  defp member_of(account, role_key \\ :member) do
    user = user_fixture()
    account_user = account_user_fixture(user, account, role_key)
    {user, account_user}
  end

  defp preloaded(account, key),
    do: account.id |> Authorization.template_role(key) |> Repo.preload(:role_permissions)

  describe "seeding" do
    test "a new account has Owner, Admin and Member from the templates" do
      account = account_fixture()
      owner = preloaded(account, "owner")
      admin = preloaded(account, "admin")
      member = preloaded(account, "member")

      assert {owner.name, owner.description} == {"Owner", "Full access to the account"}
      assert {admin.name, admin.description} == {"Admin", "Manages users and roles"}
      assert {member.name, member.description} == {"Member", "Standard access"}
      assert Role.permission_names(owner) == []
      assert Enum.sort(Role.permission_names(admin)) == Enum.sort(Catalog.template(:admin))

      assert Enum.sort(Role.permission_names(member)) == [
               "api_keys:manage",
               "fixture:view",
               "mcp:connect",
               "members:view"
             ]
    end

    test "seed_roles/1 returns Owner, Admin, Member in order" do
      account = Repo.insert!(%GoodBase.Accounts.Account{name: "Raw", slug: "raw-account"})
      assert {:ok, roles} = Authorization.seed_roles(account)
      assert Enum.map(roles, & &1.template_key) == ["owner", "admin", "member"]
    end

    test "template_role/2 is nil for an unknown key" do
      assert Authorization.template_role(account_fixture().id, "nope") == nil
    end

    test "create_account_with_owner/2 makes the user an owner" do
      user = user_fixture()
      assert {:ok, account} = GoodBase.Accounts.create_account_with_owner(%{name: "Acme"}, user)
      assert {:ok, %{owner?: true}} = Authorization.resolve(user, account)
    end

    test "create_account_with_owner/2 with invalid attrs returns the changeset" do
      user = user_fixture()
      assert {:error, %Ecto.Changeset{}} = GoodBase.Accounts.create_account_with_owner(%{}, user)
      assert Repo.aggregate(Role, :count) == 0
    end
  end

  describe "resolve/2" do
    test "an owner holds the whole catalog, including what no template grants" do
      account = account_fixture()
      {user, _} = member_of(account, :owner)

      assert {:ok, resolved} = Authorization.resolve(user, account)
      assert resolved.owner?
      assert "fixture:restricted" in resolved.permissions
      assert resolved.permissions == Catalog.names()
      assert %AccountUser{} = resolved.account_user
    end

    test "permissions are the union of the member's roles" do
      account = account_fixture()
      {user, account_user} = member_of(account)
      extra = role_fixture(account, %{permissions: ["fixture:restricted"]})
      :ok = assign_role(account_user, extra)

      assert {:ok, resolved} = Authorization.resolve(user, account)
      refute resolved.owner?
      assert "fixture:restricted" in resolved.permissions
      assert "members:view" in resolved.permissions
      assert "fixture:view" in resolved.permissions
    end

    test "a member with no roles resolves to no permissions" do
      account = account_fixture()
      user = user_fixture()

      {:ok, _} =
        GoodBase.Accounts.create_account_user(%{user_id: user.id, account_id: account.id})

      assert {:ok, %{owner?: false, permissions: permissions}} =
               Authorization.resolve(user, account)

      assert MapSet.size(permissions) == 0
    end

    test "a grant outside the catalog is ignored" do
      account = account_fixture()
      {user, account_user} = member_of(account)
      role = role_fixture(account)
      Repo.insert!(%RolePermission{role_id: role.id, permission: "gone:gone"})
      :ok = assign_role(account_user, role)

      assert {:ok, %{permissions: permissions}} = Authorization.resolve(user, account)
      refute "gone:gone" in permissions
    end

    test "a user who is not a member is unauthorized" do
      assert {:error, :unauthorized} = Authorization.resolve(user_fixture(), account_fixture())
    end

    test "roles of another account do not count" do
      account = account_fixture()
      {user, _} = member_of(account)
      other = account_fixture()
      assert {:error, :unauthorized} = Authorization.resolve(user, other)
    end
  end

  describe "load_scope/2" do
    test "fills account, membership and permissions" do
      account = account_fixture()
      {user, account_user} = member_of(account, :admin)

      assert {:ok, %Scope{} = scope} = Authorization.load_scope(Scope.for_user(user), account)
      assert scope.account.id == account.id
      assert scope.account_user.id == account_user.id
      refute scope.owner?
      assert "roles:manage" in scope.permissions
    end

    test "is unauthorized for a non-member" do
      assert {:error, :unauthorized} =
               Authorization.load_scope(Scope.for_user(user_fixture()), account_fixture())
    end
  end

  describe "can?/2 and authorize/2" do
    test "can? reads the scope and is false for nil and for a scope without an account" do
      account = account_fixture()
      {user, _} = member_of(account, :admin)
      scope = account_scope_fixture(user, account)

      assert Authorization.can?(scope, "roles:manage")
      refute Authorization.can?(nil, "roles:manage")
      refute Authorization.can?(Scope.for_user(user), "roles:manage")
    end

    test "can? raises for an unknown permission" do
      assert_raise ArgumentError, fn -> Authorization.can?(nil, "roles:veiw") end
    end

    test "authorize returns the resolved permissions" do
      account = account_fixture()
      {user, _} = member_of(account, :admin)
      scope = account_scope_fixture(user, account)

      assert {:ok, %{permissions: permissions}} = Authorization.authorize(scope, "roles:manage")
      assert "roles:manage" in permissions
    end

    test "authorize is unauthorized for nil and for a scope without an account" do
      assert {:error, :unauthorized} = Authorization.authorize(nil, "roles:manage")

      assert {:error, :unauthorized} =
               Authorization.authorize(Scope.for_user(user_fixture()), "roles:manage")
    end

    test "authorize re-resolves: a scope built before a role was removed no longer authorizes" do
      account = account_fixture()
      {user, account_user} = member_of(account, :admin)
      scope = account_scope_fixture(user, account)

      Repo.delete_all(from r in AccountUserRole, where: r.account_user_id == ^account_user.id)

      assert Authorization.can?(scope, "roles:manage")
      assert {:error, :unauthorized} = Authorization.authorize(scope, "roles:manage")
    end
  end

  describe "covers_role?/2" do
    test "an admin covers Member and Admin but not Owner or a role granting fixture:restricted" do
      account = account_fixture()
      {user, _} = member_of(account, :admin)
      {:ok, resolved} = Authorization.resolve(user, account)

      refunder =
        role_fixture(account, %{permissions: ["fixture:restricted"]})
        |> Repo.preload(:role_permissions)

      assert Authorization.covers_role?(resolved, preloaded(account, "member"))
      assert Authorization.covers_role?(resolved, preloaded(account, "admin"))
      refute Authorization.covers_role?(resolved, preloaded(account, "owner"))
      refute Authorization.covers_role?(resolved, refunder)
    end

    test "an owner covers every role" do
      account = account_fixture()
      {user, _} = member_of(account, :owner)
      {:ok, resolved} = Authorization.resolve(user, account)

      refunder =
        role_fixture(account, %{permissions: ["fixture:restricted"]})
        |> Repo.preload(:role_permissions)

      for key <- ["owner", "admin", "member"] do
        assert Authorization.covers_role?(resolved, preloaded(account, key))
      end

      assert Authorization.covers_role?(resolved, refunder)
    end

    test "accepts a scope" do
      account = account_fixture()
      {user, _} = member_of(account, :admin)
      scope = account_scope_fixture(user, account)
      assert Authorization.covers_role?(scope, preloaded(account, "member"))
      refute Authorization.covers_role?(scope, preloaded(account, "owner"))
    end
  end
end
