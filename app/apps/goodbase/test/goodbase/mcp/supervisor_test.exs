defmodule GoodBase.MCP.SupervisorTest do
  # Not async: these tests change global application env and :persistent_term.
  use ExUnit.Case, async: false

  import GoodBase.MCPEnv

  alias GoodBase.Authorization.Rule
  alias GoodBase.MCP.Policy

  test "with no override the test env serves the default server" do
    assert GoodBase.MCP.server() == GoodBase.MCP.DefaultServer
    assert Policy.rules() == %{"whoami" => %Rule{scope: "mcp:read", permission: nil}}
  end

  test "put_mcp_server/1 restarts the runtime on the given server and stores its rules" do
    runtime = Process.whereis(GoodBase.MCP.Runtime)

    put_mcp_server(GoodBase.MCPFixtures.Server)

    assert GoodBase.MCP.server() == GoodBase.MCPFixtures.Server
    assert %{"list_notes" => _, "add_note" => _, "whoami" => _} = Policy.rules()
    assert restarted = Process.whereis(GoodBase.MCP.Runtime)
    assert restarted != runtime
  end

  test "the running app has its MCP processes" do
    assert Process.whereis(GoodBase.MCP.Supervisor)
    assert Process.whereis(GoodBase.MCP.Runtime)
    assert Process.whereis(GoodBase.Oauth.MetadataCache)
  end

  test "rules/0 raises when no server has stored its rules" do
    stored = Policy.rules()
    on_exit(fn -> Policy.store(stored) end)
    :persistent_term.erase({Policy, :rules})

    assert_raise RuntimeError, ~r/GoodBase.MCP.Supervisor/, fn -> Policy.rules() end
  end

  test "init/1 raises naming the config key when the server is invalid" do
    put_mcp_env(server: GoodBase.MCPFixtures.NotAServer)

    assert_raise ArgumentError, ~r/config :goodbase, GoodBase.MCP, server:.*NotAServer/s, fn ->
      GoodBase.MCP.Supervisor.init([])
    end
  end

  test "init/1 raises with the policy error for an unruled tool" do
    put_mcp_env(server: GoodBase.MCPFixtures.UnruledServer)
    assert_raise ArgumentError, ~r/loose/, fn -> GoodBase.MCP.Supervisor.init([]) end
  end

  test "init/1 stores the server's rules and returns the runtime child" do
    put_mcp_env(server: GoodBase.MCPFixtures.Server)
    assert {:ok, {_flags, [_runtime]}} = GoodBase.MCP.Supervisor.init([])

    assert %{"list_notes" => %Rule{scope: "mcp:read"}, "add_note" => %Rule{scope: "mcp:write"}} =
             Policy.rules()
  end
end
