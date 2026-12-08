defmodule GoodBase.MCPConfigTest do
  # Not async: these tests change the global GoodBase.MCP application env.
  use ExUnit.Case, async: false

  import GoodBase.MCPEnv, only: [put_mcp_env: 1]

  alias GoodBase.MCP

  test "enabled?/0 defaults to true and reads config" do
    assert MCP.enabled?()
    put_mcp_env(enabled: false)
    refute MCP.enabled?()
  end

  test "children/1 is empty when the feature is disabled" do
    assert MCP.children(false) == []
    assert MCP.children(true) == [GoodBase.MCP.Supervisor, GoodBase.Oauth.MetadataCache]
  end

  test "children/0 reads the enabled switch" do
    put_mcp_env(enabled: false)
    assert MCP.children() == []
    put_mcp_env(enabled: true)
    assert MCP.children() == [GoodBase.MCP.Supervisor, GoodBase.Oauth.MetadataCache]
  end

  test "server/0 defaults to the default server module and reads config" do
    assert MCP.server() == GoodBase.MCP.DefaultServer
    put_mcp_env(server: MyApp.Server)
    assert MCP.server() == MyApp.Server
  end
end
