defmodule GoodBase.MCP.DefaultAdminToolsTest do
  use ExUnit.Case, async: true

  @moduletag :mcp

  alias GoodBase.MCP.{AdminTools, DefaultAdminServer, Policy}

  defmodule Extra do
    @moduledoc false
    use GoodBase.MCP.Tools

    access "extra_ping", scope: :read, superadmin: true

    tool "extra_ping", "Ping" do
      run(fn _args, state -> {:ok, %{content: [%{type: "text", text: "pong"}]}, state} end)
    end
  end

  defmodule WithDefaults do
    @moduledoc false
    use GoodBase.MCP.Server,
      admin: true,
      default_tools: true,
      name: "with-defaults",
      version: "0.0.1",
      components: [GoodBase.MCP.AdminTools.Users, GoodBase.MCP.DefaultAdminToolsTest.Extra]
  end

  test "components/0 lists the default admin tools in order" do
    assert AdminTools.components() == [
             AdminTools.AccountProfiles,
             AdminTools.DebugLog,
             AdminTools.Workflows,
             AdminTools.Settings,
             AdminTools.FeatureFlags,
             AdminTools.Users
           ]
  end

  test "default_tools: true places the defaults before the listed components without duplicates" do
    assert WithDefaults.__goodbase_mcp_components__() ==
             [GoodBase.MCP.Tools.AdminCore | AdminTools.components()] ++ [Extra]
  end

  test "default_tools: true mounts a module once however often it is listed" do
    [{server, _bytecode}] =
      Code.compile_string("""
      defmodule GoodBase.MCP.DefaultAdminToolsTest.Repeated do
        use GoodBase.MCP.Server,
          admin: true,
          default_tools: true,
          name: "repeated",
          version: "0.0.1",
          components: [
            GoodBase.MCP.AdminTools.Users,
            GoodBase.MCP.Tools.AdminCore,
            GoodBase.MCP.AdminTools.Users,
            GoodBase.MCP.DefaultAdminToolsTest.Extra,
            GoodBase.MCP.Tools.AdminCore
          ]
      end
      """)

    assert server.__goodbase_mcp_components__() == WithDefaults.__goodbase_mcp_components__()
    assert {:ok, _rules} = Policy.build(server, :admin)
  end

  test "a component listed twice without default_tools is still a duplicate" do
    assert_raise CompileError, ~r/Duplicate tool/, fn ->
      Code.compile_string("""
      defmodule GoodBase.MCP.DefaultAdminToolsTest.Duplicated do
        use GoodBase.MCP.Server,
          admin: true,
          name: "duplicated",
          version: "0.0.1",
          components: [GoodBase.MCP.Tools.AdminCore]
      end
      """)
    end
  end

  test "default_tools: must be a boolean" do
    assert_raise ArgumentError, ~r/default_tools: must be a boolean, got: :yes/, fn ->
      Code.compile_string("""
      defmodule GoodBase.MCP.DefaultAdminToolsTest.NotBoolean do
        use GoodBase.MCP.Server,
          admin: true,
          default_tools: :yes,
          name: "not-boolean",
          version: "0.0.1"
      end
      """)
    end
  end

  test "default_tools: true without admin: true raises" do
    assert_raise ArgumentError, ~r/default_tools/, fn ->
      Code.compile_string("""
      defmodule GoodBase.MCP.DefaultAdminToolsTest.Bad do
        use GoodBase.MCP.Server, default_tools: true, name: "bad", version: "0.0.1"
      end
      """)
    end
  end

  test "DefaultAdminServer keeps its components" do
    assert DefaultAdminServer.__goodbase_mcp_components__() ==
             [GoodBase.MCP.Tools.AdminCore | AdminTools.components()]
  end

  test "DefaultAdminServer serves exactly these modules, in this order" do
    assert DefaultAdminServer.__goodbase_mcp_components__() == [
             GoodBase.MCP.Tools.AdminCore,
             GoodBase.MCP.AdminTools.AccountProfiles,
             GoodBase.MCP.AdminTools.DebugLog,
             GoodBase.MCP.AdminTools.Workflows,
             GoodBase.MCP.AdminTools.Settings,
             GoodBase.MCP.AdminTools.FeatureFlags,
             GoodBase.MCP.AdminTools.Users
           ]
  end

  test "the tools Arbor registers are those of the reported components" do
    for server <- [DefaultAdminServer, WithDefaults] do
      components = server.__goodbase_mcp_components__()

      for component <- components, do: assert(tool_names(component) != [])
      assert tool_names(server) == Enum.flat_map(components, &tool_names/1)
    end
  end

  defp tool_names(module), do: Enum.map(module.__mcp_dsl_component__().tools, & &1.id)

  test "policy builds for a default-tools server" do
    assert {:ok, rules} = Policy.build(WithDefaults, :admin)
    assert Map.has_key?(rules, "extra_ping")
    assert Map.has_key?(rules, "query_account_profiles")
  end
end
