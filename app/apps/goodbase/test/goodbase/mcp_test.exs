defmodule GoodBase.MCPTest do
  use GoodBase.DataCase, async: true

  @moduletag :mcp

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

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

  test "new accounts seed mcp:connect on Admin and Member" do
    account = account_fixture()

    for key <- ["admin", "member"] do
      role = Authorization.template_role(account.id, key) |> Repo.preload(:role_permissions)
      assert "mcp:connect" in Enum.map(role.role_permissions, & &1.permission)
    end
  end
end
