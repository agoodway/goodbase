defmodule GoodBase.MCPTest do
  use GoodBase.DataCase, async: true

  @moduletag :mcp

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Accounts
  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.MCP

  describe "connect_scope/2" do
    test "a member with mcp:connect gets a loaded scope" do
      %{user: user, account: account} = member_with_template_role("member")
      assert {:ok, scope} = MCP.connect_scope(user, account)
      assert scope.account.id == account.id
      assert MapSet.member?(scope.permissions, "mcp:connect")
    end

    test "a member whose roles lack mcp:connect is unauthorized" do
      %{user: user, account: account} = member_with_custom_role(permissions: ["members:view"])
      assert {:error, :unauthorized} = MCP.connect_scope(user, account)
    end

    test "a non-member is unauthorized" do
      assert {:error, :unauthorized} = MCP.connect_scope(user_fixture(), account_fixture())
    end
  end

  describe "connect_admin_scope/1" do
    test "a superadmin gets a user-only scope with no account" do
      user = superadmin_fixture()
      assert {:ok, scope} = MCP.connect_admin_scope(user)
      assert scope.user.id == user.id
      assert scope.account == nil
      assert Scope.superadmin?(scope)
    end

    test "a non-superadmin is unauthorized" do
      assert {:error, :unauthorized} = MCP.connect_admin_scope(user_fixture())
    end

    test "a stale superadmin struct is unauthorized after revocation" do
      user = superadmin_fixture()
      {:ok, _revoked} = Accounts.set_superadmin(user, false)
      assert {:error, :unauthorized} = MCP.connect_admin_scope(user)
    end
  end

  test "new accounts seed mcp:connect on Admin and Member" do
    account = account_fixture()

    for key <- ["admin", "member"] do
      role = Authorization.template_role(account.id, key) |> Repo.preload(:role_permissions)
      assert "mcp:connect" in Enum.map(role.role_permissions, & &1.permission)
    end
  end
end
