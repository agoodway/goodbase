defmodule GoodBase.MCPConfigTest do
  # Not async: these tests change the global GoodBase.MCP application env.
  use ExUnit.Case, async: false

  @moduletag :mcp

  import GoodBase.MCPEnv, only: [put_mcp_env: 1]

  alias GoodBase.MCP

  test "enabled?/0 defaults to true and reads config" do
    assert MCP.enabled?()
    put_mcp_env(enabled: false)
    refute MCP.enabled?()
  end

  test "children/1 is empty when the feature is disabled" do
    assert MCP.children(false) == []
    assert MCP.children(true) == [GoodBase.MCP.Supervisor]
  end

  test "children/0 reads the enabled switch" do
    put_mcp_env(enabled: false)
    assert MCP.children() == []
    put_mcp_env(enabled: true)
    assert MCP.children() == [GoodBase.MCP.Supervisor]
  end

  test "server/0 defaults to the default server module and reads config" do
    assert MCP.server() == GoodBase.MCP.DefaultServer
    put_mcp_env(server: MyApp.Server)
    assert MCP.server() == MyApp.Server
  end

  test "admin_server/0 defaults to nil and admin_enabled?/0 requires enabled and admin_server" do
    assert MCP.admin_server() == nil
    refute MCP.admin_enabled?()

    put_mcp_env(admin_server: GoodBase.MCP.DefaultAdminServer)
    assert MCP.admin_server() == GoodBase.MCP.DefaultAdminServer
    assert MCP.admin_enabled?()

    put_mcp_env(enabled: false, admin_server: GoodBase.MCP.DefaultAdminServer)
    refute MCP.admin_enabled?()
  end
end
