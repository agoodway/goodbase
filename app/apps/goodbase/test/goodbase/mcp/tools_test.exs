defmodule GoodBase.MCP.ToolsTest do
  use ExUnit.Case, async: true

  @moduletag :mcp

  alias Arbor.MCP.Server.RequestContext
  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.MCP.{Context, DefaultAdminServer, DefaultServer}
  alias GoodBase.MCP.Tools.{AdminCore, Core}
  alias GoodBase.MCPFixtures.{AdminServer, AdminTools, NoteTools, Server}

  describe "access/2" do
    test "requires scope and permission" do
      assert_raise ArgumentError, ~r/permission/, fn ->
        Code.compile_string("""
        defmodule GoodBase.MCP.ToolsTest.BadAccess1 do
          use GoodBase.MCP.Tools
          access "x", scope: :read
        end
        """)
      end

      assert_raise ArgumentError, ~r/scope/, fn ->
        Code.compile_string("""
        defmodule GoodBase.MCP.ToolsTest.BadAccess2 do
          use GoodBase.MCP.Tools
          access "x", scope: :admin, permission: nil
        end
        """)
      end

      assert_raise ArgumentError, ~r/scope/, fn ->
        Code.compile_string("""
        defmodule GoodBase.MCP.ToolsTest.BadAccess3 do
          use GoodBase.MCP.Tools
          access "x", permission: nil
        end
        """)
      end
    end

    test "refuses a second rule for the same tool" do
      assert_raise ArgumentError, ~r/"x"/, fn ->
        Code.compile_string("""
        defmodule GoodBase.MCP.ToolsTest.BadAccess4 do
          use GoodBase.MCP.Tools
          access "x", scope: :read, permission: nil
          access "x", scope: :write, permission: nil
        end
        """)
      end
    end

    test "is collected into __mcp_access__/0 in declaration order" do
      assert NoteTools.__mcp_access__() == [
               {"list_notes", :read, "members:view", false},
               {"add_note", :write, "members:invite", false}
             ]

      assert AdminTools.__mcp_access__() == [
               {"admin_ping", :read, nil, true},
               {"admin_write", :write, nil, true}
             ]
    end

    test "service_account: is kept beside the rules, by tool" do
      assert Core.__mcp_access__() == [{"whoami", :read, nil, false}]
      assert Core.__mcp_access_options__() == %{"whoami" => [service_account: true]}
      assert NoteTools.__mcp_access_options__() == %{}

      assert_raise ArgumentError, ~r/superadmin: true/, fn ->
        Code.compile_string("""
        defmodule GoodBase.MCP.ToolsTest.BadAccess7 do
          use GoodBase.MCP.Tools
          access "x", scope: :read, superadmin: true, service_account: true
        end
        """)
      end
    end

    test "rejects superadmin_login: true, which only API actions can check" do
      assert_raise ArgumentError, ~r/superadmin_login: true is for API actions/, fn ->
        Code.compile_string("""
        defmodule GoodBase.MCP.ToolsTest.BadAccess9 do
          use GoodBase.MCP.Tools
          access "x", scope: :read, superadmin_login: true
        end
        """)
      end
    end

    test "rejects superadmin: true combined with permission: or unknown options" do
      assert_raise ArgumentError, ~r/superadmin: true/, fn ->
        Code.compile_string("""
        defmodule GoodBase.MCP.ToolsTest.BadAccess5 do
          use GoodBase.MCP.Tools
          access "x", scope: :read, superadmin: true, permission: "members:view"
        end
        """)
      end

      assert_raise ArgumentError, ~r/unknown option/, fn ->
        Code.compile_string("""
        defmodule GoodBase.MCP.ToolsTest.BadAccess6 do
          use GoodBase.MCP.Tools
          access "x", scope: :read, super_admin: true
        end
        """)
      end
    end
  end

  describe "use GoodBase.MCP.Server" do
    test "prepends Core to account server components and AdminCore to admin servers" do
      tools = Server.__mcp_dsl_component__().tools
      assert Enum.map(tools, & &1.id) == ["whoami", "list_notes", "add_note", "show_board"]
      assert hd(tools).module == Core
      assert Server.__goodbase_mcp_audience__() == :account

      admin_tools = AdminServer.__mcp_dsl_component__().tools
      assert hd(admin_tools).id == "whoami"
      assert hd(admin_tools).module == AdminCore
      assert AdminServer.__goodbase_mcp_audience__() == :admin
    end

    test "rejects a non-boolean admin: option" do
      assert_raise ArgumentError, ~r/admin: must be a boolean/, fn ->
        Code.compile_string("""
        defmodule GoodBase.MCP.ToolsTest.BadAdminOptServer do
          use GoodBase.MCP.Server, admin: :yes, name: "bad", version: "0.0.1"
        end
        """)
      end
    end

    test "a tool name exposed by two components fails to compile" do
      assert_raise CompileError, ~r/Duplicate tool "whoami"/, fn ->
        Code.compile_string("""
        defmodule GoodBase.MCP.ToolsTest.DuplicateTools do
          use GoodBase.MCP.Tools

          access "whoami", scope: :read, permission: nil

          tool "whoami", "A second whoami" do
            run(fn _args, state -> {:ok, GoodBase.MCP.Result.ok(%{}), state} end)
          end
        end

        defmodule GoodBase.MCP.ToolsTest.DuplicateServer do
          use GoodBase.MCP.Server,
            name: "duplicate",
            version: "0.0.1",
            components: [GoodBase.MCP.ToolsTest.DuplicateTools]
        end
        """)
      end
    end

    test "marks the module as a server and starts with empty state" do
      assert DefaultServer.__goodbase_mcp_server__()
      assert DefaultServer.init([]) == {:ok, %{}}
    end

    test "passes the server name, version and instructions through" do
      assert %{"name" => "goodbase", "version" => "0.1.0"} = DefaultServer.__server_info__()
      assert DefaultServer.__server_instructions__() =~ "whoami"
    end
  end

  describe "whoami" do
    test "returns the user, the account and the granted scopes" do
      account = %Account{name: "Acme", slug: "acme"}
      user = %User{email: "ada@example.com"}

      ctx = %Context{
        scope: %Scope{user: user, account: account},
        oauth_scopes: ["mcp:read"]
      }

      assert {:ok, result, %{}} =
               in_request(ctx, fn -> DefaultServer.handle_call_tool("whoami", %{}, %{}) end)

      assert structured(result) == %{
               "principal_kind" => "user",
               "email" => "ada@example.com",
               "service_account" => nil,
               "time_zone" => "Etc/UTC",
               "account" => %{"name" => "Acme", "slug" => "acme", "time_zone" => "Etc/UTC"},
               "scopes" => ["mcp:read"]
             }
    end

    test "resolves effective time zone from user then account" do
      account = %Account{name: "Acme", slug: "acme", time_zone: "America/Chicago"}
      user = %User{email: "ada@example.com", time_zone: nil}

      ctx = %Context{
        scope: %Scope{user: user, account: account},
        oauth_scopes: ["mcp:read"]
      }

      assert {:ok, result, %{}} =
               in_request(ctx, fn -> DefaultServer.handle_call_tool("whoami", %{}, %{}) end)

      assert %{
               "time_zone" => "America/Chicago",
               "account" => %{"time_zone" => "America/Chicago"}
             } = structured(result)

      ctx_override = %Context{
        scope: %Scope{user: %{user | time_zone: "Asia/Tokyo"}, account: account},
        oauth_scopes: ["mcp:read"]
      }

      assert {:ok, result, %{}} =
               in_request(ctx_override, fn ->
                 DefaultServer.handle_call_tool("whoami", %{}, %{})
               end)

      assert %{
               "time_zone" => "Asia/Tokyo",
               "account" => %{"time_zone" => "America/Chicago"}
             } = structured(result)
    end

    test "admin whoami returns the superadmin and scopes with no account" do
      user = %User{email: "ops@example.com", superadmin: true}
      ctx = %Context{scope: %Scope{user: user}, oauth_scopes: ["mcp:read"]}

      assert {:ok, result, %{}} =
               in_request(ctx, fn -> DefaultAdminServer.handle_call_tool("whoami", %{}, %{}) end)

      assert structured(result) == %{
               "email" => "ops@example.com",
               "superadmin" => true,
               "scopes" => ["mcp:read"]
             }
    end
  end

  describe "Context.current/0" do
    test "reads the context of the request being handled" do
      ctx = %Context{scope: %Scope{}, oauth_scopes: ["mcp:write"]}
      assert in_request(ctx, &Context.current/0) == ctx
    end

    test "raises outside an MCP request" do
      assert_raise RuntimeError, ~r/MCP request/, fn -> Context.current() end
    end
  end

  defp in_request(ctx, fun) do
    request = %RequestContext{
      method: "tools/call",
      request_id: 1,
      request?: true,
      era: :modern,
      application_context: ctx
    }

    Arbor.MCP.Server.Context.with_context(request, fun)
  end

  defp structured(result), do: result[:structuredContent] || result["structuredContent"]
end
