defmodule GoodBase.MCP.AccountProfilesTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  alias Arbor.MCP.Server.RequestContext
  alias GoodBase.AccountProfiles.{Override, Query}
  alias GoodBase.{Accounts, Authorization, MCP, MCPEnv}
  alias GoodBase.MCP.{Context, DefaultAdminServer, DefaultServer, Policy}

  @moduletag :mcp
  @read "query_account_profiles"
  @preview "preview_account_profile_change"
  @apply "apply_account_profile_change"

  test "account runtime grants no management actions when admin is disabled" do
    MCPEnv.put_mcp_servers(server: DefaultServer, admin_server: nil)
    refute MCP.admin_enabled?()
    ctx = %Context{scope: user_scope_fixture(), oauth_scopes: ["mcp:read"]}

    request = %RequestContext{
      method: "tools/list",
      request_id: 1,
      request?: true,
      era: :modern,
      application_context: ctx
    }

    assert {:ok, tools, nil, %{}} =
             Arbor.MCP.Server.Context.with_context(request, fn ->
               DefaultServer.handle_list_tools(nil, %{})
             end)

    assert Query.account_actions() -- Enum.map(tools, & &1.name) == []
    assert Enum.all?(Query.account_actions(), &(Policy.rules()[&1].scope == "mcp:read"))
    refute Enum.any?([@read, @preview, @apply], &Map.has_key?(Policy.rules(), &1))
  end

  test "operator rules and fresh authority span preview, apply and stale retries" do
    MCPEnv.put_mcp_servers(admin_server: DefaultAdminServer)
    assert Policy.rules(:admin)[@read].scope == "mcp:read"
    assert Policy.rules(:admin)[@preview].scope == "mcp:write"
    assert Policy.rules(:admin)[@apply].scope == "mcp:write"
    scope = user_scope_fixture(superadmin_fixture())

    command = %{
      "action" => "set_global",
      "key" => "mcp.operation.whoami",
      "value" => "deny",
      "reason" => "Retire"
    }

    preview = invoke(DefaultAdminServer, scope, @preview, %{"command" => command})
    assert token = preview.structuredContent["token"]
    args = %{"command" => command, "token" => token}
    assert invoke(DefaultAdminServer, scope, @apply, args).structuredContent
    assert error(invoke(DefaultAdminServer, scope, @apply, args)) == "stale_preview"
    assert {:ok, _} = Accounts.set_superadmin(scope.user, false)

    assert error(invoke(DefaultAdminServer, scope, @read, %{"query" => %{"action" => "list"}})) ==
             "unauthorized"

    assert error(invoke(DefaultAdminServer, scope, @preview, %{"command" => command})) ==
             "unauthorized"
  end

  test "account reads match the shared projection and exclude internal details" do
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account)
    {:ok, scope} = Authorization.load_scope(user_scope_fixture(user), account)

    Repo.insert!(%Override{
      account_id: account.id,
      key: "usage.mcp",
      value: %{"value" => 50},
      internal: true,
      reason: "private note",
      expires_at: DateTime.add(DateTime.utc_now(), 60)
    })

    for action <- Query.account_actions() do
      result = invoke(DefaultServer, scope, action, %{"key" => "usage.mcp"})

      assert {:ok, expected} =
               GoodBase.AccountProfiles.query(scope, %Query{action: action, key: "usage.mcp"})

      assert result.structuredContent == MCP.Result.jsonable(expected)
      refute inspect(result) =~ "private note"
    end
  end

  defp error(result) do
    assert result.isError
    hd(result.content).text
  end

  defp invoke(server, scope, name, args) do
    ctx = %Context{scope: scope, oauth_scopes: ["mcp:read", "mcp:write"]}

    request = %RequestContext{
      method: "tools/call",
      request_id: 1,
      request?: true,
      era: :modern,
      application_context: ctx
    }

    {:ok, result, %{}} =
      Arbor.MCP.Server.Context.with_context(request, fn ->
        server.handle_call_tool(name, args, %{})
      end)

    result
  end
end
