defmodule GoodBaseWeb.MCPExtensionsTest do
  use GoodBaseWeb.MCPCase, async: false

  alias Arbor.MCP.Server.Runtime
  alias GoodBase.MCP
  alias GoodBase.MCPAppsFixtures, as: Fixtures
  alias GoodBase.{MCPEnv, TestEnv}

  @uri "ui://notes/board-v1.html"
  @panel "example.org/panel"
  @apps Fixtures.load(:clients)["capabilities"]["apps"]
  @board %{"example.org/board" => %{"tool" => "refresh_board"}}
  @status %{"example.org/status" => %{"tool" => "admin_status"}}

  defmodule BoardExtension do
    def declarations do
      %{
        server_extensions: %{
          "example.org/board" => %{
            value: %{"tool" => "refresh_board"},
            requires: ["refresh_board"]
          }
        },
        tool_meta: %{"show_board" => %{"example.org/panel" => %{"launch" => true}}},
        resource_meta: %{
          "ui://notes/board-v1.html" => %{"example.org/panel" => %{"mode" => "wide"}}
        }
      }
    end
  end

  defmodule AdminExtension do
    def declarations do
      %{
        server_extensions: %{
          "example.org/status" => %{
            value: %{"tool" => "admin_status"},
            requires: ["admin_status"]
          }
        }
      }
    end
  end

  defmodule AdminBase do
    use GoodBase.MCP.Server,
      admin: true,
      name: "operators",
      version: "2",
      instructions: "Operator tools only"
  end

  defmodule HeaderTools do
    use GoodBase.MCP.Tools

    access("a_measure", scope: :read, permission: nil)

    tool "a_measure", "Measure a value" do
      input_schema(%{
        "type" => "object",
        "properties" => %{"value" => %{"type" => "number", "x-mcp-header" => "measure"}}
      })

      run(fn args, state -> {:ok, args, state} end)
    end

    access("b_count", scope: :read, permission: nil)

    tool "b_count", "Count items" do
      input_schema(%{
        "type" => "object",
        "properties" => %{"value" => %{"type" => "integer", "x-mcp-header" => "count"}}
      })

      run(fn args, state -> {:ok, args, state} end)
    end

    def declarations do
      %{
        server_extensions: %{
          "example.org/measure" => %{value: %{}, requires: ["a_measure"]},
          "example.org/count" => %{value: %{}, requires: ["b_count"]}
        }
      }
    end
  end

  defmodule HeaderServer do
    use GoodBase.MCP.Server,
      name: "headers",
      version: "1",
      page_size: 1,
      components: [HeaderTools]
  end

  defmodule ExtraPrompt do
    use GoodBase.MCP.Tools
    access("prompt:summary", kind: :prompt, scope: :read, permission: nil)

    prompt "summary", "Summary" do
      render(fn _, state -> {:ok, "Summarize notes", state} end)
    end
  end

  defmodule Collision do
    use GoodBase.MCP.Tools
    alias Arbor.MCP.Apps

    access("ui://notes/dynamic.html", scope: :read, permission: nil)

    resource "ui://notes/dynamic.html", "Dynamic" do
      mime_type("text/html;profile=mcp-app")

      read(fn %{uri: uri}, state ->
        {:ok, item} = Apps.html(uri, "<title>Dynamic</title>")
        item = Map.put(item, "_meta", %{"example.org/panel" => "original"})
        {:ok, %{contents: [item]}, state}
      end)
    end

    def declarations do
      %{resource_meta: %{"ui://notes/dynamic.html" => %{"example.org/panel" => "replacement"}}}
    end
  end

  setup :setup_mcp_account

  setup do
    # Restore both registrations and server config before MCPEnv restarts the original runtime.
    MCPEnv.put_extra_mcp_components([])
    TestEnv.put_env_on_exit(:goodbase, :extra_admin_mcp_components, [])
    TestEnv.put_env_on_exit(:goodbase, :extra_mcp_extensions, board: BoardExtension)
    TestEnv.put_env_on_exit(:goodbase, :extra_admin_mcp_extensions, status: AdminExtension)
    MCPEnv.put_mcp_env(server: Fixtures.Server, components: [], admin_server: nil, middleware: [])
  end

  test "both protocols discover past page one, omit inaccessible tools and isolate admin", ctx do
    MCPEnv.put_mcp_env(
      server: Fixtures.PagedBaseServer,
      components: [Fixtures.Board, Fixtures.Catalog, ExtraPrompt],
      admin_server: AdminBase,
      admin_components: [Fixtures.Admin]
    )

    restart()
    mcp = %{ctx.mcp | token: access_token(ctx.user, ctx.account, scope: "mcp:read")}
    restricted = restricted_caller()
    admin = admin_access_token(superadmin_fixture())

    for protocol <- [:modern, :legacy] do
      {allowed, first_page} = discover(protocol, mcp, @apps)
      assert %{"tools" => [%{"name" => "model_summary"}], "nextCursor" => _} = first_page
      assert allowed["capabilities"]["extensions"] == @board
      assert allowed["capabilities"]["prompts"] == %{}
      assert server_name(allowed) == "apps"

      for {caller, caps} <- [{restricted, @apps}, {mcp, %{}}] do
        {limited, _} = discover(protocol, caller, caps)
        assert limited["capabilities"] == Map.delete(allowed["capabilities"], "extensions")
      end

      {operator, _} = discover(protocol, %{account: :admin, token: admin}, @apps)
      assert server_name(operator) == "operators"
      assert operator["instructions"] == "Operator tools only"
      assert operator["capabilities"]["extensions"] == @status
      refute Map.has_key?(operator["capabilities"], "prompts")

      for result <- [allowed, operator] do
        assert result["capabilities"]["tools"] == %{"listChanged" => true}
        assert result["capabilities"]["resources"] == %{}
      end
    end
  end

  for protocol <- [:modern, :legacy] do
    test "#{protocol} composite admin dispatch serves the status tool and its view" do
      MCPEnv.put_mcp_env(admin_server: AdminBase, admin_components: [Fixtures.Admin])
      restart()
      assert mounted_config(MCP.AdminRuntime).handler == MCP.CompositeServer.Admin

      token = admin_access_token(superadmin_fixture(), scope: "mcp:read")
      admin = client(unquote(protocol), %{account: :admin, token: token}, @apps)
      uri = "ui://admin/status.html"

      assert [
               %{"name" => "admin_status", "_meta" => %{"ui" => %{"resourceUri" => ^uri}}},
               %{"name" => "whoami"}
             ] = admin.("tools/list", %{})["tools"]

      status = admin.("tools/call", %{"name" => "admin_status", "arguments" => %{}})
      assert status["structuredContent"] == %{"status" => "ready"}

      assert [%{"uri" => ^uri, "mimeType" => "text/html;profile=mcp-app"}] =
               admin.("resources/list", %{})["resources"]

      assert [%{"uri" => ^uri, "mimeType" => "text/html;profile=mcp-app", "text" => html}] =
               admin.("resources/read", %{"uri" => uri})["contents"]

      assert html == "<!doctype html><title>Status</title>"
    end
  end

  test "oversized legacy declarations negotiate the same text profile that tools/list uses", %{
    mcp: mcp
  } do
    restart()
    large = Map.put(@apps, "experimental", %{"data" => String.duplicate("a", 66_000)})
    {init, page} = discover(:legacy, mcp, large)
    names = Enum.map(page["tools"], & &1["name"])
    assert "show_board" in names
    refute "refresh_board" in names
    refute init["capabilities"]["extensions"]

    {allowed, page} = discover(:legacy, mcp, @apps)
    assert allowed["capabilities"]["extensions"] == @board
    assert Enum.any?(page["tools"], &(&1["name"] == "refresh_board"))
  end

  for {path, server, extras} <- [
        {:direct, HeaderServer, []},
        {:composite, Fixtures.PagedBaseServer, [HeaderTools]}
      ] do
    @tag capture_log: true
    test "#{path} paging and discovery both respect modern header eligibility", %{mcp: mcp} do
      MCPEnv.put_mcp_env(server: unquote(server), components: unquote(extras))
      TestEnv.put_env_on_exit(:goodbase, :extra_mcp_extensions, headers: HeaderTools)
      restart()

      {legacy, first} = discover(:legacy, mcp, %{})
      assert [%{"name" => "a_measure"}] = first["tools"]

      assert legacy["capabilities"]["extensions"] == %{
               "example.org/measure" => %{},
               "example.org/count" => %{}
             }

      {modern, first} = discover(:modern, mcp, %{})

      assert %{"tools" => [%{"name" => "b_count"} = tool], "nextCursor" => cursor} = first

      assert tool["inputSchema"]["properties"]["value"] == %{
               "type" => "integer",
               "x-mcp-header" => "count"
             }

      assert modern["capabilities"]["extensions"] == %{"example.org/count" => %{}}
      last = client(:modern, mcp, %{}).("tools/list", %{"cursor" => cursor})
      assert [%{"name" => "whoami"}] = last["tools"]
      refute last["nextCursor"]
    end
  end

  test "direct discovery survives restart with one hook and no static references", %{mcp: mcp} do
    restart()

    for phase <- [:initial, :restarted] do
      if phase == :restarted do
        :ok = Supervisor.terminate_child(MCP.Supervisor, MCP.Runtime)
        assert {:ok, _} = Supervisor.restart_child(MCP.Supervisor, MCP.Runtime)
      end

      config = mounted_config(MCP.Runtime)
      assert config.handler == Fixtures.Server
      assert [{MCP.ClientCapabilities, _} | _] = config.middleware
      assert Enum.count(config.middleware, &(elem(&1, 0) == MCP.Discovery)) == 1
      refute Map.has_key?(Fixtures.Server.__server_capabilities__(), "extensions")
      {result, _} = discover(:modern, mcp, @apps)
      assert result["capabilities"]["extensions"] == @board
    end
  end

  test "only linked tools and compatible read contents get metadata", %{mcp: mcp} do
    restart()

    for protocol <- [:modern, :legacy], caps <- [@apps, %{}] do
      client = client(protocol, mcp, caps)
      tool = board(client)
      assert tool["_meta"]["example.org/category"] == "notes"
      read = client.("resources/read", %{"uri" => @uri})
      assert %{"contents" => [%{"uri" => @uri} = item]} = read
      assert item["text"] =~ "Notes board"
      assert item["_meta"]["ui"]["permissions"] == %{}
      refute read["_meta"][@panel]

      if caps == @apps do
        assert tool["_meta"]["ui"]["resourceUri"] == @uri
        assert tool["_meta"][@panel] == %{"launch" => true}
        assert item["_meta"][@panel] == %{"mode" => "wide"}
      else
        refute tool["_meta"][@panel]
        refute item["_meta"][@panel]
      end

      result = client.("tools/call", %{"name" => "show_board", "arguments" => %{}})
      assert result["_meta"]["example.org/sentinel"] == "view-only-42"
      refute result["_meta"][@panel]
    end

    fallback = board(client(:modern, restricted_caller(), @apps))
    assert fallback["_meta"] == %{"example.org/category" => "notes"}
  end

  test "disabled registrations preserve baseline discovery and descriptors", %{mcp: mcp} do
    TestEnv.put_env_on_exit(:goodbase, :extra_mcp_extensions, board: false)
    restart()
    modern = client(:modern, mcp, @apps)
    assert %{"cacheScope" => "public", "ttlMs" => ttl} = result = modern.("server/discover", %{})
    assert ttl > 0
    legacy = legacy_session(mcp_path(mcp.account), mcp.token, @apps)

    for response <- [result, legacy.initialize],
        do: refute(response["capabilities"]["extensions"])

    assert board(modern)["_meta"]["ui"]["resourceUri"] == @uri
    refute board(modern)["_meta"][@panel]
  end

  test "startup rejects a provider registered on the wrong audience" do
    MCPEnv.put_mcp_env(admin_server: Fixtures.AdminServer)
    TestEnv.put_env_on_exit(:goodbase, :extra_admin_mcp_extensions, board: BoardExtension)

    assert_raise ArgumentError, ~r/admin MCP extension.*refresh_board/, fn ->
      MCP.Supervisor.init([])
    end
  end

  test "a conflicting dynamic key fails only the decorated read", %{mcp: mcp} do
    MCPEnv.put_mcp_env(components: [Collision])
    TestEnv.put_env_on_exit(:goodbase, :extra_mcp_extensions, collision: Collision)
    restart()
    params = %{"uri" => "ui://notes/dynamic.html"}
    body = request(1, "resources/read", params, @apps)
    conn = post_mcp(build_conn(), mcp.account, mcp.token, body)
    assert %{"error" => %{"code" => -32_603}} = json_response(conn, 200)
    assert %{"contents" => [item]} = client(:modern, mcp, %{}).("resources/read", params)
    assert item["_meta"][@panel] == "original"
  end

  defp restart do
    :ok = Supervisor.terminate_child(GoodBase.Supervisor, MCP.Supervisor)
    {:ok, _} = Supervisor.restart_child(GoodBase.Supervisor, MCP.Supervisor)
  end

  defp mounted_config(runtime) do
    {:ok, ref} = Runtime.ref(runtime)
    {:ok, route} = Runtime.Admission.route(Runtime.Ref.table(ref))
    route.config
  end

  defp restricted_caller do
    %{user: user, account: account} = member_with_custom_role(permissions: ["mcp:connect"])
    %{account: account, token: access_token(user, account, scope: "mcp:read")}
  end

  defp board(client),
    do: Enum.find(client.("tools/list", %{})["tools"], &(&1["name"] == "show_board"))

  defp server_name(%{"serverInfo" => info}), do: info["name"]
  defp server_name(result), do: result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"]

  defp discover(:modern, mcp, caps) do
    send_request = client(:modern, mcp, caps)

    assert %{"cacheScope" => "private", "ttlMs" => 0} =
             result = send_request.("server/discover", %{})

    {result, send_request.("tools/list", %{})}
  end

  defp discover(:legacy, mcp, caps) do
    session = session(mcp, caps)
    page = post_legacy_mcp(session, mcp.token, 1, "tools/list") |> json_response(200)
    {session.initialize, page["result"]}
  end

  defp session(%{account: :admin, token: token}, caps),
    do: legacy_session(admin_mcp_path(), token, caps)

  defp session(mcp, caps), do: legacy_session(mcp_path(mcp.account), mcp.token, caps)

  defp client(:legacy, mcp, caps) do
    session = session(mcp, caps)

    fn method, params ->
      conn = post_legacy_mcp(session, mcp.token, method, method, params)
      json_response(conn, 200)["result"]
    end
  end

  defp client(:modern, mcp, caps) do
    fn method, params ->
      body = request(1, method, params, caps)

      conn =
        case mcp.account do
          :admin -> post_admin_mcp(build_conn(), mcp.token, body)
          account -> post_mcp(build_conn(), account, mcp.token, body)
        end

      json_response(conn, 200)["result"]
    end
  end
end
