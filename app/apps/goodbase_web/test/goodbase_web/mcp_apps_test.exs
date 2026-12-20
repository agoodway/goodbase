defmodule GoodBaseWeb.MCPAppsTest do
  use GoodBaseWeb.MCPCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Arbor.MCP.Server.DSL.Builder
  alias Arbor.MCP.Server.Runtime
  alias GoodBase.Authorization.RolePermission
  alias GoodBase.MCP
  alias GoodBase.MCP.Tools.Core
  alias GoodBase.MCPAppsFixtures, as: Fixtures
  alias GoodBase.MCPEnv
  alias GoodBase.MCPFixtures.NoteTools
  alias GoodBase.{Repo, TestEnv}

  @profiles Fixtures.load(:clients)["capabilities"]
  @board Fixtures.load(:board)
  @results Fixtures.load(:results)
  @catalog Fixtures.load(:catalog)
  @parity @catalog["parity"]
  @view "ui://notes/board-v1.html"
  @read %{"uri" => @view}
  @show %{"name" => "show_board", "arguments" => @board["arguments"]}
  @refresh %{"name" => "refresh_board", "arguments" => @board["arguments"]}
  @paged [
    {Fixtures.PagedServer, [], Fixtures.PagedServer},
    {Fixtures.PagedBaseServer, [Fixtures.Board, Fixtures.Catalog], MCP.CompositeServer}
  ]

  setup_all do
    for key <- [:extra_mcp_components, :extra_admin_mcp_components, :extra_mcp_middleware] do
      TestEnv.put_env_on_exit(:goodbase, key, [])
    end

    MCPEnv.put_mcp_servers(
      server: Fixtures.Server,
      components: [],
      middleware: [],
      admin_server: Fixtures.AdminServer,
      admin_components: []
    )
  end

  setup tags do
    NoteTools.observe()
    member = member_with_custom_role(permissions: ["mcp:connect", "members:view"])
    Fixtures.put_result(member.account, "accountA")
    token = access_token(member.user, member.account, scope: Map.get(tags, :scope, "mcp:read"))
    Map.put(member, :token, token)
  end

  for protocol <- [:modern, :legacy] do
    describe "#{protocol}" do
      @describetag protocol: protocol

      test "both handlers return the same permitted declarations paged and unpaged", ctx do
        for {server, components, handler} <- [
              {Fixtures.Server, [], Fixtures.Server},
              {Fixtures.BaseServer, [Fixtures.Board, Fixtures.Catalog], MCP.CompositeServer}
              | @paged
            ] do
          MCPEnv.put_mcp_servers(server: server, components: components)
          assert mounted_handler(MCP.Runtime) == handler
          client = host(ctx)

          if server in [Fixtures.PagedServer, Fixtures.PagedBaseServer] do
            assert_pages(client, "tools", expected_tools())
            assert_pages(client, "resources", expected_views())
          else
            assert list(client, "tools") == expected_tools()
            assert list(client, "resources") == expected_views()
          end

          assert_view(client)
          assert_board(client, @show, "accountA")
          Fixtures.put_result(ctx.account, "updatedA")
          assert_board(client, @refresh, "updatedA")
          Fixtures.put_result(ctx.account, "accountA")
        end
      end

      for {server, components, handler} <- @paged, key <- ["resources", "tools"] do
        @tag server: server, components: components, handler: handler, key: key
        test "#{inspect(handler)} rejects a stale #{key} cursor after permission loss", ctx do
          MCPEnv.put_mcp_servers(server: ctx.server, components: ctx.components)
          assert mounted_handler(MCP.Runtime) == ctx.handler
          client = host(ctx)
          method = ctx.key <> "/list"

          {prefix, next, remaining} =
            case ctx.key do
              "resources" ->
                summary = resource("ui://notes/summary.html")
                {[resource(@view)], summary, [summary]}

              "tools" ->
                before_refresh = [tool("model_summary"), tool("note_count")]

                {before_refresh ++ [tool("refresh_board")], tool("show_board"),
                 before_refresh ++ [fallback(), whoami()]}
            end

          continuation =
            Enum.reduce(prefix, %{}, fn item, params ->
              page = result(client, method, params)
              assert page[ctx.key] == [item]
              %{"cursor" => Map.fetch!(page, "nextCursor")}
            end)

          assert result(client, method, continuation)[ctx.key] == [next]
          revoke(ctx.role, "members:view")
          assert_rpc_error(client, method, continuation, -32_602)
          assert_pages(client, ctx.key, remaining)
        end
      end

      test "text and incompatible hosts keep the fallback, even between Apps requests", ctx do
        apps = host(ctx)

        for profile <- ["text", "wrongMime"] do
          client = host(ctx, profile)
          assert list(apps, "tools") == expected_tools()
          assert list(client, "tools") == text_tools()
          assert list(client, "resources") == []
          assert_board(client, @show, "accountA")
          assert_view(client)
          assert list(apps, "resources") == expected_views()
        end
      end

      test "refresh distinguishes an empty board from a tool error and recovers", ctx do
        client = host(ctx)

        for key <- ["empty", "error", "updatedA"] do
          Fixtures.put_result(ctx.account, key)
          assert_board(client, @refresh, key)
        end
      end

      test "the next read, refresh and discovery use the member's current role", ctx do
        client = host(ctx)
        assert list(client, "tools") == expected_tools()
        assert list(client, "resources") == expected_views()
        revoke(ctx.role, "members:view")

        assert_rpc_error(client, "resources/read", @read, -32_003)
        assert_rpc_error(client, "tools/call", @refresh, -32_003)
        refute_received {:mcp_tool_ran, _, _}

        assert list(client, "tools") ==
                 [tool("model_summary"), tool("note_count"), fallback(), whoami()]

        assert list(client, "resources") == [resource("ui://notes/summary.html")]
        assert_board(client, @show, "accountA")

        revoke(ctx.role, "mcp:connect")
        assert %{"error" => "not_found"} = rpc(client, "tools/list") |> json_response(404)
      end

      @tag scope: "mcp:write"
      test "a write-only token neither discovers nor reads the board", ctx do
        client = host(ctx)
        assert list(client, "tools") == [tool("archive_notes")]
        assert list(client, "resources") == [resource("ui://notes/archive.html")]

        for {method, params} <- [
              {"tools/call", @show},
              {"tools/call", @refresh},
              {"resources/read", @read}
            ] do
          conn = rpc(client, method, params)
          assert %{"error" => "insufficient_scope"} = json_response(conn, 403)
          assert [challenge] = get_resp_header(conn, "www-authenticate")
          assert challenge =~ ~s(scope="mcp:read")
        end

        refute_received {:mcp_tool_ran, _, _}
      end

      test "one user's two grants keep the same note ID scoped to different accounts", ctx do
        other = account_fixture()
        account_user_fixture(ctx.user, other, :owner)
        Fixtures.put_result(other, "accountB")
        token = access_token(ctx.user, other, scope: "mcp:read")
        a = host(ctx)
        b = host(%{ctx | account: other, token: token})

        assert_board(a, @show, "accountA")
        assert_board(b, @show, "accountB")
        assert_invalid_token(%{b | token: ctx.token})
        Fixtures.put_result(ctx.account, "updatedA")
        assert_board(a, @refresh, "updatedA")
        assert_board(b, @refresh, "accountB")
      end

      test "admin discovery, calls and reads never cross the account boundary", ctx do
        token = admin_access_token(superadmin_fixture(), scope: "mcp:read")
        admin = host(%{ctx | account: :admin, token: token})
        account = host(ctx)
        uri = "ui://admin/status.html"

        assert mounted_handler(MCP.AdminRuntime) == Fixtures.AdminServer

        assert [
                 %{"name" => "admin_status", "_meta" => %{"ui" => %{"resourceUri" => ^uri}}},
                 %{"name" => "whoami"}
               ] = list(admin, "tools")

        assert [%{"uri" => ^uri}] = list(admin, "resources")
        assert [%{"uri" => ^uri}] = result(admin, "resources/read", %{"uri" => uri})["contents"]
        status = %{"name" => "admin_status", "arguments" => %{}}
        assert %{"status" => "ready"} = result(admin, "tools/call", status)["structuredContent"]
        assert_rpc_error(account, "tools/call", status, -32_602)
        assert_rpc_error(account, "resources/read", %{"uri" => uri}, -32_002)
        assert_rpc_error(admin, "tools/call", @show, -32_602)
        assert_rpc_error(admin, "resources/read", @read, -32_002)
        assert_invalid_token(%{admin | token: ctx.token})
        assert_invalid_token(%{account | token: token})
      end

      test "ordinary resources remain readable without Apps on the composite handler", ctx do
        MCPEnv.put_mcp_components([Fixtures.Ordinary])
        assert mounted_handler(MCP.Runtime) == MCP.CompositeServer
        client = host(ctx, "text")
        assert list(client, "resources") == [@catalog["ordinary"]]
        params = %{"uri" => @catalog["ordinary"]["uri"]}

        assert [%{"text" => "Read the notes board."}] =
                 result(client, "resources/read", params)["contents"]
      end
    end
  end

  @tag protocol: :modern
  test "a cursor follows the selected list, not unrelated client capabilities", ctx do
    MCPEnv.put_mcp_server(Fixtures.PagedServer)
    apps = host(ctx)
    first = result(apps, "tools/list", %{})
    continuation = %{"cursor" => Map.fetch!(first, "nextCursor")}
    other = put_in(apps.capabilities["roots"], %{"listChanged" => true})

    assert result(other, "tools/list", continuation)["tools"] == [tool("note_count")]
    assert_rpc_error(host(ctx, "text"), "tools/list", continuation, -32_602)
    assert_rpc_error(apps, "resources/list", continuation, -32_602)

    {:ok, _, old_offset, _} = Builder.list_page(expected_tools(), nil, 1, nil)
    assert_rpc_error(apps, "tools/list", %{"cursor" => old_offset}, -32_602)
  end

  @tag protocol: :legacy
  test "a rejected initialization issues no session and leaves the next host text-only", ctx do
    failed = legacy_initialize(admin_mcp_path(), ctx.token, @profiles["apps"])
    assert %{"error" => "invalid_token"} = json_response(failed, 401)
    assert get_resp_header(failed, "mcp-session-id") == []
    token = admin_access_token(superadmin_fixture(), scope: "mcp:read")
    admin = host(%{ctx | account: :admin, token: token}, "text")
    assert list(admin, "resources") == []
    assert delete_legacy_session(admin.session, token).status == 204
    assert rpc(admin, "resources/list").status == 404
  end

  @tag protocol: :legacy
  test "deleting one session leaves its sibling live, and restart retires the sibling", ctx do
    apps = host(ctx)
    text = host(ctx, "text")
    assert list(apps, "tools") == expected_tools()
    assert delete_legacy_session(apps.session, ctx.token).status == 204
    assert rpc(apps, "tools/list").status == 404
    assert list(text, "tools") == text_tools()
    MCPEnv.put_mcp_server(Fixtures.Server)
    assert rpc(text, "tools/list").status == 404
    assert list(host(ctx, "text"), "resources") == []
  end

  @tag protocol: :legacy
  test "expiry retires the initialized profile", ctx do
    ttl = 500
    MCPEnv.put_mcp_servers(extra_services: [sessions: [options: [session_ttl_ms: ttl]]])
    apps = host(ctx)
    assert list(apps, "resources") == expected_views()
    Process.send_after(self(), :past_ttl, ttl + 1)
    assert_receive :past_ttl, 2_000
    assert rpc(apps, "resources/list").status == 404
    assert list(host(ctx, "text"), "resources") == []
  end

  defp mounted_handler(runtime) do
    {:ok, ref} = Runtime.ref(runtime)
    {:ok, route} = Runtime.Admission.route(Runtime.Ref.table(ref))
    route.config.handler
  end

  defp host(ctx, profile \\ "apps") do
    caps = Map.fetch!(@profiles, profile)

    case ctx.protocol do
      :modern ->
        %{account: ctx.account, token: ctx.token, capabilities: caps}

      :legacy ->
        path = if ctx.account == :admin, do: admin_mcp_path(), else: mcp_path(ctx.account)
        %{session: legacy_session(path, ctx.token, caps), token: ctx.token}
    end
  end

  defp rpc(client, method, params \\ %{}) do
    id = System.unique_integer([:positive])

    case client do
      %{session: session} ->
        post_legacy_mcp(session, client.token, id, method, params)

      %{account: account, capabilities: caps} ->
        body = request(id, method, params, caps)

        if account == :admin do
          post_admin_mcp(build_conn(), client.token, body)
        else
          post_mcp(build_conn(), account, client.token, body)
        end
    end
  end

  defp result(client, method, params) do
    conn = rpc(client, method, params)
    assert %{"result" => result} = json_response(conn, 200)

    if Map.has_key?(client, :capabilities) and method != "tools/call" do
      assert %{"cacheScope" => "private", "ttlMs" => 0} = result
    end

    result
  end

  defp list(client, key) do
    result = result(client, key <> "/list", %{})
    refute Map.has_key?(result, "nextCursor")
    Map.fetch!(result, key)
  end

  defp assert_pages(client, key, expected) do
    method = key <> "/list"
    assert_rpc_error(client, method, %{"cursor" => "!"}, -32_602)

    last = List.last(expected)

    Enum.reduce(expected, %{}, fn item, params ->
      page = result(client, method, params)
      assert page[key] == [item]

      if item == last do
        refute Map.has_key?(page, "nextCursor")
      else
        assert is_binary(page["nextCursor"]) and page["nextCursor"] != ""
        %{"cursor" => page["nextCursor"]}
      end
    end)
  end

  defp assert_board(client, %{"name" => name} = params, key) do
    actual = result(client, "tools/call", params)
    expected = Map.fetch!(@results, key)
    assert actual["content"] == expected["content"]
    assert actual["structuredContent"] == expected["structuredContent"]
    assert actual["_meta"]["example.org/sentinel"] == expected["_meta"]["example.org/sentinel"]
    assert Map.get(actual, "isError", false) == Map.get(expected, "isError", false)
    assert_received {:mcp_tool_ran, ^name, %{}}
    refute_received {:mcp_tool_ran, _, _}
  end

  defp assert_view(client) do
    assert [%{"uri" => @view, "mimeType" => "text/html;profile=mcp-app", "text" => html} = view] =
             result(client, "resources/read", @read)["contents"]

    assert html =~ "<title>Notes board</title>"
    assert view["_meta"]["ui"]["csp"] == %{"connectDomains" => [], "resourceDomains" => []}
    assert view["_meta"]["ui"]["permissions"] == %{}
  end

  defp assert_rpc_error(client, method, params, code) do
    assert %{"error" => %{"code" => ^code}} = rpc(client, method, params) |> json_response(200)
  end

  defp assert_invalid_token(client) do
    for method <- ["tools/list", "resources/list"] do
      assert %{"error" => "invalid_token"} = rpc(client, method) |> json_response(401)
    end
  end

  defp revoke(role, permission) do
    assert {1, _} =
             Repo.delete_all(
               from(p in RolePermission,
                 where: p.role_id == ^role.id and p.permission == ^permission
               )
             )
  end

  defp expected_tools, do: Enum.map(@parity["withBoardReadApps"]["tools"], &tool/1)
  defp expected_views, do: Enum.map(@parity["withBoardReadApps"]["resources"], &resource/1)

  defp tool("whoami"), do: whoami()
  defp tool(name), do: Enum.find(@board["tools"] ++ @parity["tools"], &(&1["name"] == name))

  defp resource(uri),
    do: Enum.find(@board["resources"] ++ @parity["resources"], &(&1["uri"] == uri))

  defp whoami do
    [core] = Core.__mcp_dsl_component__().tools
    MCP.Result.jsonable(core.definition)
  end

  defp text_tools, do: [Map.delete(tool("model_summary"), "_meta"), fallback(), whoami()]
  defp fallback, do: put_in(tool("show_board"), ["_meta"], %{"example.org/category" => "notes"})
end
