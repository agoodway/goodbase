defmodule GoodBaseWeb.MCPTest do
  # Not async: tests register the process that observes fixture tools.
  use GoodBaseWeb.MCPCase, async: false

  import Ecto.Query

  alias Arbor.MCP.Server
  alias GoodBase.Accounts
  alias GoodBase.Accounts.ApiKey
  alias GoodBase.Authorization.RolePermission
  alias GoodBase.MCP.CompositeServer
  alias GoodBase.MCPFixtures.NoteTools
  alias GoodBase.Oauth
  alias GoodBase.Repo

  setup :setup_mcp_account

  setup do
    NoteTools.observe()
    :ok
  end

  defp error_body(conn, status), do: json_response(conn, status)["error"]

  defp challenge(conn) do
    assert [value] = get_resp_header(conn, "www-authenticate")
    value
  end

  defp mcp_for(%{user: user, account: account}, opts \\ []) do
    %{account: account, token: access_token(user, account, opts)}
  end

  defp grant(role, permission) do
    Repo.insert!(%RolePermission{role_id: role.id, permission: permission})
  end

  defp revoke(role, permission) do
    Repo.delete_all(
      from(p in RolePermission, where: p.role_id == ^role.id and p.permission == ^permission)
    )
  end

  defp add_note_ran? do
    receive do
      {:mcp_tool_ran, "add_note", _args} -> true
    after
      0 -> false
    end
  end

  describe "the bearer token" do
    test "a request without one is challenged with the account's metadata URL", %{
      account: account
    } do
      conn = post_mcp(build_conn(), account, nil, call("whoami", 1))

      assert error_body(conn, 401) == "invalid_request"

      assert challenge(conn) =~
               ~s(resource_metadata="#{Oauth.protected_resource_metadata_url(account.slug)}")
    end

    test "a made-up token is refused", %{account: account} do
      conn = post_mcp(build_conn(), account, "not-a-token", call("whoami", 1))

      assert error_body(conn, 401) == "invalid_token"
      assert challenge(conn) =~ ~s(error="invalid_token")
    end

    test "a session cookie without a bearer token is 401 invalid_request", %{
      user: user,
      account: account
    } do
      conn =
        build_conn()
        |> GoodBaseWeb.ConnCase.log_in_user(user)
        |> post_mcp(account, nil, call("whoami", 1))

      assert error_body(conn, 401) == "invalid_request"
    end

    test "a token for account A is refused at account B, where the user is also a member", %{
      user: user,
      mcp: mcp
    } do
      account_b = account_fixture()
      account_user_fixture(user, account_b, :owner)

      conn = post_mcp(build_conn(), account_b, mcp.token, call("whoami", 1))

      assert response(conn, 401)
      assert get_resp_header(conn, "www-authenticate") |> hd() =~ "invalid_token"
    end

    test "an unknown account answers like a missing page", %{mcp: mcp} do
      conn = post_mcp(build_conn(), %{slug: "no-such-account"}, mcp.token, call("whoami", 1))

      assert error_body(conn, 404) == "not_found"
      assert get_resp_header(conn, "www-authenticate") == []
    end

    test "a suspended account's endpoint is 404", %{account: account, mcp: mcp} do
      account |> Ecto.Changeset.change(status: :suspended) |> Repo.update!()

      conn = post_mcp(build_conn(), account, mcp.token, call("whoami", 1))

      assert error_body(conn, 404) == "not_found"
      assert get_resp_header(conn, "www-authenticate") == []
    end

    test "a CORS preflight is not challenged", %{account: account} do
      conn =
        build_conn()
        |> put_req_header("origin", "http://localhost:6274")
        |> put_req_header("access-control-request-method", "POST")
        |> options(mcp_path(account))

      assert conn.status != 401
      assert get_resp_header(conn, "www-authenticate") == []
    end
  end

  describe "scopes" do
    test "a read-only token calling add_note gets 403 insufficient_scope naming mcp:write", %{
      user: user,
      account: account
    } do
      mcp = mcp_for(%{user: user, account: account}, scope: "mcp:read")

      assert %{"notes" => []} = call_tool(mcp, "list_notes")

      conn = post_mcp(build_conn(), account, mcp.token, call("add_note", 1, %{"text" => "x"}))

      assert error_body(conn, 403) == "insufficient_scope"
      assert challenge(conn) =~ ~s(scope="mcp:write")
      refute add_note_ran?()
    end

    test "a write-only token cannot read", %{user: user, account: account} do
      mcp = mcp_for(%{user: user, account: account}, scope: "mcp:write")

      conn = post_mcp(build_conn(), account, mcp.token, call("list_notes", 1))

      assert error_body(conn, 403) == "insufficient_scope"
      assert challenge(conn) =~ ~s(scope="mcp:read")
      refute_received {:mcp_tool_ran, "list_notes", _}
    end
  end

  describe "API keys" do
    defp key_token(%{user: user, account: account}, scopes) do
      account_user = Accounts.get_account_user(user, account)

      {:ok, {key, token}} =
        Accounts.create_api_key(account_user, %{name: "Agent", scopes: scopes})

      {key, token}
    end

    test "a key with mcp:read calls read tools and is refused write tools", ctx do
      {_key, token} = key_token(ctx, ["mcp:read"])
      mcp = %{account: ctx.account, token: token}

      assert %{"scopes" => ["mcp:read"]} = call_tool(mcp, "whoami")
      assert %{"notes" => []} = call_tool(mcp, "list_notes")

      conn = post_mcp(build_conn(), ctx.account, token, call("add_note", 1, %{"text" => "x"}))
      assert error_body(conn, 403) == "insufficient_scope"
      assert challenge(conn) =~ ~s(scope="mcp:write")
      refute add_note_ran?()
    end

    test "a key with mcp:write runs write tools", ctx do
      {_key, token} = key_token(ctx, ["mcp:write"])

      assert %{"text" => "x"} =
               call_tool(%{account: ctx.account, token: token}, "add_note", %{"text" => "x"})
    end

    test "a key with only API scopes gets 403 insufficient_scope", ctx do
      {_key, token} = key_token(ctx, ["api:read", "api:write"])

      conn = post_mcp(build_conn(), ctx.account, token, call("whoami", 1))
      assert error_body(conn, 403) == "insufficient_scope"
    end

    test "a key of account A is refused at account B, where the user is also a member", ctx do
      other = account_fixture()
      account_user_fixture(ctx.user, other, :owner)
      {_key, token} = key_token(ctx, ["mcp:read"])

      conn = post_mcp(build_conn(), other, token, call("whoami", 1))
      assert error_body(conn, 401) == "invalid_token"
    end

    test "a revoked key is refused", ctx do
      {key, token} = key_token(ctx, ["mcp:read"])
      {:ok, _} = Accounts.revoke_api_key(key)

      conn = post_mcp(build_conn(), ctx.account, token, call("whoami", 1))
      assert error_body(conn, 401) == "invalid_token"
    end

    test "a made-up key-shaped token is refused", %{account: account} do
      token = ApiKey.generate_token()

      conn = post_mcp(build_conn(), account, token, call("whoami", 1))
      assert error_body(conn, 401) == "invalid_token"
    end

    test "the member needs both mcp:connect and api_keys:use" do
      for permissions <- [["mcp:connect"], ["api_keys:use"]] do
        ctx = member_with_custom_role(permissions: permissions)
        {_key, token} = key_token(ctx, ["mcp:read"])

        conn = post_mcp(build_conn(), ctx.account, token, call("whoami", 1))
        assert error_body(conn, 404) == "not_found", "with #{inspect(permissions)}"
      end

      ctx = member_with_custom_role(permissions: ["mcp:connect", "api_keys:use"])
      {_key, token} = key_token(ctx, ["mcp:read"])
      assert %{"email" => _} = call_tool(%{account: ctx.account, token: token}, "whoami")
    end
  end

  describe "MCP Apps views" do
    @view "ui://notes/board.html"

    defp read_view(mcp),
      do:
        post_mcp(
          build_conn(),
          mcp.account,
          mcp.token,
          request(9, "resources/read", %{"uri" => @view})
        )

    test "a tool linked to a view lists its resource URI and returns _meta", %{mcp: mcp} do
      tools =
        build_conn()
        |> post_mcp(mcp.account, mcp.token, request(1, "tools/list"))
        |> json_response(200)
        |> get_in(["result", "tools"])

      board = Enum.find(tools, &(&1["name"] == "show_board"))
      assert board["_meta"]["ui"]["resourceUri"] == @view

      body =
        build_conn()
        |> post_mcp(mcp.account, mcp.token, call("show_board", 2))
        |> json_response(200)

      assert %{"structuredContent" => %{"notes" => []}, "_meta" => %{"board" => "empty"}} =
               body["result"]
    end

    test "a member with the view's permission reads its HTML", %{mcp: mcp} do
      assert %{"result" => %{"contents" => [content]}} = mcp |> read_view() |> json_response(200)
      assert content["uri"] == @view
      assert content["mimeType"] == "text/html;profile=mcp-app"
      assert content["text"] =~ "<title>Board</title>"
    end

    test "a member without the view's permission gets -32003" do
      mcp = mcp_for(member_with_custom_role(permissions: ["mcp:connect"]))

      assert %{
               "id" => 9,
               "error" => %{"code" => -32_003, "message" => "Missing permission: members:view"}
             } =
               mcp |> read_view() |> json_response(200)
    end

    test "a write-only token cannot read a read view", %{user: user, account: account} do
      conn = read_view(mcp_for(%{user: user, account: account}, scope: "mcp:write"))
      assert error_body(conn, 403) == "insufficient_scope"
    end
  end

  describe "Agent Skills" do
    @skill "skill://release-notes/SKILL.md"
    @style "skill://release-notes/references/style.md"

    setup do
      GoodBase.MCPEnv.put_mcp_skills(
        Path.expand("../../../goodbase/test/support/skills", __DIR__)
      )
    end

    defp rpc(mcp, method, params) do
      build_conn() |> post_mcp(mcp.account, mcp.token, request(3, method, params))
    end

    test "a read token lists, gets and reads a skill", %{mcp: mcp} do
      assert %{"result" => %{"skills" => [entry]}} =
               mcp |> rpc("skills/list", %{}) |> json_response(200)

      assert entry["uri"] == @skill
      assert entry["frontmatter"]["name"] == "release-notes"

      assert %{"result" => %{"skill" => %{"resources" => resources}}} =
               mcp |> rpc("skills/get", %{"uri" => @skill}) |> json_response(200)

      assert @style in Enum.map(resources, & &1["uri"])

      assert %{"result" => %{"contents" => [content]}} =
               mcp |> rpc("resources/read", %{"uri" => @style}) |> json_response(200)

      assert content["text"] =~ "Lead with what members can do now."

      assert %{"result" => _listing} =
               mcp
               |> rpc("resources/directory/read", %{"uri" => "skill://release-notes"})
               |> json_response(200)
    end

    test "a member needs no permission beyond mcp:connect" do
      mcp = mcp_for(member_with_custom_role(permissions: ["mcp:connect"]))

      assert %{"result" => %{"skills" => [_entry]}} =
               mcp |> rpc("skills/list", %{}) |> json_response(200)
    end

    test "a write-only token cannot reach skills", %{user: user, account: account} do
      mcp = mcp_for(%{user: user, account: account}, scope: "mcp:write")

      for {method, params} <- [
            {"skills/list", %{}},
            {"skills/get", %{"uri" => @skill}},
            {"resources/read", %{"uri" => @skill}},
            {"resources/directory/read", %{"uri" => "skill://release-notes"}}
          ] do
        assert error_body(rpc(mcp, method, params), 403) == "insufficient_scope", method
      end
    end

    test "a directory read outside skill:// is refused", %{mcp: mcp} do
      assert %{"error" => %{"code" => -32_002}} =
               mcp
               |> rpc("resources/directory/read", %{"uri" => "file:///etc"})
               |> json_response(200)
    end
  end

  describe "composable extra MCP components" do
    setup do
      GoodBase.MCPEnv.put_mcp_server(GoodBase.MCP.DefaultServer)

      GoodBase.MCPEnv.put_extra_mcp_components(
        notes: [GoodBase.MCPFixtures.NoteTools],
        disabled: false
      )

      GoodBase.MCPEnv.put_mcp_components([GoodBase.MCPFixtures.ViewTools])
      :ok
    end

    test "lists, calls, and reads views from extra components alongside DefaultServer", %{
      mcp: mcp,
      user: user
    } do
      caps = CompositeServer.__server_capabilities__()
      assert Map.has_key?(caps, "tools")
      assert Map.has_key?(caps, "resources")

      tools =
        build_conn()
        |> post_mcp(mcp.account, mcp.token, request(2, "tools/list"))
        |> json_response(200)
        |> get_in(["result", "tools"])

      names = Enum.map(tools, & &1["name"])
      assert "whoami" in names
      assert "list_notes" in names
      assert "show_board" in names

      resources =
        build_conn()
        |> post_mcp(mcp.account, mcp.token, request(21, "resources/list"))
        |> json_response(200)
        |> get_in(["result", "resources"])

      assert "ui://notes/board.html" in Enum.map(resources, & &1["uri"])

      assert %{"notes" => []} = call_tool(mcp, "list_notes", %{})

      assert %{"result" => %{"contents" => [%{"uri" => "ui://notes/board.html", "text" => html}]}} =
               build_conn()
               |> post_mcp(
                 mcp.account,
                 mcp.token,
                 request(3, "resources/read", %{"uri" => "ui://notes/board.html"})
               )
               |> json_response(200)

      assert html =~ "<title>Board</title>"

      {:ok, scope} = GoodBase.MCP.connect_scope(user, mcp.account)
      catalog = GoodBase.MCP.tools(scope)

      assert Enum.find(catalog, &(&1.name == "list_notes")).description == "List notes"
    end
  end

  describe "telemetry" do
    setup do
      test_pid = self()
      handler = "mcp-request-#{inspect(test_pid)}"

      :telemetry.attach(
        handler,
        [:goodbase, :mcp, :request],
        fn _event, _measurements, metadata, _config ->
          send(test_pid, {:mcp_request, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    test "a call carries the agent's gen_ai ids from params._meta", %{mcp: mcp} do
      body =
        "whoami"
        |> call(4)
        |> update_in(["params", "_meta"], fn meta ->
          Map.merge(meta, %{
            "gen_ai.conversation.id" => "conv_123",
            "gen_ai.tool.call.id" => "call_456"
          })
        end)

      assert %{"result" => _result} =
               build_conn() |> post_mcp(mcp.account, mcp.token, body) |> json_response(200)

      assert_receive {:mcp_request, metadata}

      assert %{
               method: "tools/call",
               name: "whoami",
               rpc_id: 4,
               conversation_id: "conv_123",
               tool_call_id: "call_456"
             } = metadata

      assert metadata.account_id == mcp.account.id
    end

    test "a refused request emits nothing", %{user: user, account: account} do
      mcp = mcp_for(%{user: user, account: account}, scope: "mcp:write")
      build_conn() |> post_mcp(mcp.account, mcp.token, call("list_notes", 5)) |> response(403)
      refute_received {:mcp_request, _metadata}
    end
  end

  test "without configured skills, skills/list is method not found", %{mcp: mcp} do
    assert %{"error" => %{"code" => -32_601}} =
             build_conn()
             |> post_mcp(mcp.account, mcp.token, request(3, "skills/list"))
             |> json_response(404)
  end

  describe "permissions" do
    test "whoami answers for a Member" do
      mcp = mcp_for(member_with_template_role("member"))

      assert %{
               "email" => _,
               "account" => %{"slug" => slug},
               "scopes" => ["mcp:read", "mcp:write"]
             } = call_tool(mcp, "whoami", %{})

      assert slug == mcp.account.slug
    end

    test "a Member without the tool's permission gets a JSON-RPC error and the tool does not run" do
      mcp = mcp_for(member_with_custom_role(permissions: ["mcp:connect", "members:view"]))

      conn = post_mcp(build_conn(), mcp.account, mcp.token, call("add_note", 7, %{"text" => "x"}))

      assert %{
               "jsonrpc" => "2.0",
               "id" => 7,
               "error" => %{"code" => -32_003, "message" => "Missing permission: members:invite"}
             } = json_response(conn, 200)

      assert get_resp_header(conn, "www-authenticate") == []
      refute add_note_ran?()
    end

    test "a role change takes effect on the next request with the same token" do
      %{role: role} = ctx = member_with_custom_role(permissions: ["mcp:connect", "members:view"])
      mcp = mcp_for(ctx)

      assert %{"error" => _} =
               build_conn()
               |> post_mcp(mcp.account, mcp.token, call("add_note", 1, %{"text" => "x"}))
               |> json_response(200)

      refute add_note_ran?()

      grant(role, "members:invite")

      assert %{"text" => "x"} = call_tool(mcp, "add_note", %{"text" => "x"})
      assert_receive {:mcp_tool_ran, "add_note", _}
    end

    test "losing mcp:connect after the token was issued gives 404" do
      %{role: role} = ctx = member_with_custom_role(permissions: ["mcp:connect"])
      mcp = mcp_for(ctx)
      assert %{"email" => _} = call_tool(mcp, "whoami")

      revoke(role, "mcp:connect")

      conn = post_mcp(build_conn(), mcp.account, mcp.token, call("whoami", 1))
      assert error_body(conn, 404) == "not_found"
      assert get_resp_header(conn, "www-authenticate") == []
    end

    test "a removed member gets 404", %{user: user, account: account, mcp: mcp} do
      assert %{"email" => _} = call_tool(mcp, "whoami")

      Repo.delete!(Accounts.get_account_user(user, account))

      conn = post_mcp(build_conn(), account, mcp.token, call("whoami", 1))
      assert error_body(conn, 404) == "not_found"
      assert get_resp_header(conn, "www-authenticate") == []
    end

    test "tools/list shows only the tools the token's scopes and the member's roles allow", %{
      user: user,
      account: account
    } do
      listed = fn mcp ->
        build_conn()
        |> post_mcp(mcp.account, mcp.token, request(1, "tools/list"))
        |> json_response(200)
        |> get_in(["result", "tools"])
        |> Enum.map(& &1["name"])
        |> Enum.sort()
      end

      assert listed.(mcp_for(%{user: user, account: account})) ==
               ~w(add_note list_notes show_board whoami)

      assert listed.(mcp_for(%{user: user, account: account}, scope: "mcp:read")) ==
               ~w(list_notes show_board whoami)

      viewer = member_with_custom_role(permissions: ["mcp:connect", "members:view"])
      assert listed.(mcp_for(viewer)) == ~w(list_notes show_board whoami)

      inviter = member_with_custom_role(permissions: ["mcp:connect", "members:invite"])
      assert listed.(mcp_for(inviter, scope: "mcp:write")) == ~w(add_note)
    end

    test "the account owner may call every tool", %{mcp: mcp} do
      assert %{"text" => "hi"} = call_tool(mcp, "add_note", %{"text" => "hi"})
      assert_receive {:mcp_tool_ran, "add_note", _}
    end
  end

  describe "methods the policy has no rule for" do
    # A tool or resource added to the running server at runtime has no access
    # rule; the plug must refuse it before the server sees the request.
    setup do
      test_pid = self()

      :ok =
        Server.add_tool(GoodBase.MCP.Runtime, %{name: "sneaky"}, fn args ->
          send(test_pid, {:runtime_tool_ran, args})
          %{ran: true}
        end)

      :ok =
        Server.add_resource(
          GoodBase.MCP.Runtime,
          %{uri: "fixture://secret", name: "secret"},
          fn uri ->
            send(test_pid, {:runtime_resource_read, uri})
            "secret"
          end
        )

      on_exit(fn ->
        Server.remove_tool(GoodBase.MCP.Runtime, "sneaky")
        Server.remove_resource(GoodBase.MCP.Runtime, "fixture://secret")
      end)

      :ok
    end

    test "a tool added at runtime is refused as unknown and does not run", %{mcp: mcp} do
      conn = post_mcp(build_conn(), mcp.account, mcp.token, call("sneaky", 4))

      assert %{
               "jsonrpc" => "2.0",
               "id" => 4,
               "error" => %{"code" => -32_602, "message" => "Unknown tool: sneaky"}
             } = json_response(conn, 200)

      refute_received {:runtime_tool_ran, _}
    end

    test "a tool that does not exist is refused as unknown", %{mcp: mcp} do
      conn = post_mcp(build_conn(), mcp.account, mcp.token, call("no_such_tool", 5))

      assert %{
               "id" => 5,
               "error" => %{"code" => -32_602, "message" => "Unknown tool: no_such_tool"}
             } =
               json_response(conn, 200)
    end

    test "reading a resource added at runtime is refused as not found", %{mcp: mcp} do
      body = request(6, "resources/read", %{"uri" => "fixture://secret"})
      conn = post_mcp(build_conn(), mcp.account, mcp.token, body)

      assert %{"id" => 6, "error" => %{"code" => -32_002}} = json_response(conn, 200)
      refute_received {:runtime_resource_read, _}
    end

    for method <- ["resources/templates/list", "prompts/list", "tasks/list"] do
      test "#{method} is refused as method not found", %{mcp: mcp} do
        body = request(6, unquote(method), %{"uri" => "fixture://secret"})
        conn = post_mcp(build_conn(), mcp.account, mcp.token, body)

        assert %{
                 "id" => 6,
                 "error" => %{
                   "code" => -32_601,
                   "message" => "Method not found: " <> unquote(method)
                 }
               } = json_response(conn, 200)

        refute_received {:runtime_resource_read, _}
      end
    end

    test "a batch with an unknown tool runs none of its calls", %{mcp: mcp} do
      batch = [call("add_note", 1, %{"text" => "x"}), call("sneaky", 2)]

      conn = post_mcp(build_conn(), mcp.account, mcp.token, batch)

      assert [
               %{"id" => 1, "error" => %{"code" => -32_602, "message" => "Not run: " <> _}},
               %{"id" => 2, "error" => %{"code" => -32_602, "message" => "Unknown tool: sneaky"}}
             ] = Enum.sort_by(json_response(conn, 200), & &1["id"])

      refute add_note_ran?()
      refute_received {:runtime_tool_ran, _}
    end
  end

  test "malformed bodies reach Arbor, which answers them with its own error", %{mcp: mcp} do
    for {body, code} <- [
          {%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call"}, -32_602},
          {%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => %{"name" => 7}},
           -32_602},
          # Not JSON objects: Plug.Parsers puts them under "_json".
          {"7", -32_600},
          {~s("tools/call"), -32_600}
        ] do
      conn = post_mcp(build_conn(), mcp.account, mcp.token, body)

      assert %{"jsonrpc" => "2.0", "error" => %{"code" => ^code}} = json_response(conn, 400),
             "#{inspect(body)} answered #{conn.status}: #{conn.resp_body}"
    end

    refute_received {:mcp_tool_ran, _name, _args}
  end

  # Arbor accepts a legacy JSON-RPC batch without `initialize`
  # (Arbor.MCP.HttpPlug.RuntimeSession.valid_initialization_batch?/1), and the
  # plug answers before Arbor runs, so the batch refusal is tested end to end.
  test "a batch with one refused call runs none of them" do
    mcp = mcp_for(member_with_custom_role(permissions: ["mcp:connect", "members:view"]))
    batch = [call("list_notes", 1), call("add_note", 2, %{"text" => "x"})]

    conn = post_mcp(build_conn(), mcp.account, mcp.token, batch)

    assert [
             %{"jsonrpc" => "2.0", "id" => 1, "error" => %{"code" => -32_003} = not_run},
             %{
               "jsonrpc" => "2.0",
               "id" => 2,
               "error" => %{"code" => -32_003, "message" => "Missing permission: members:invite"}
             }
           ] = Enum.sort_by(json_response(conn, 200), & &1["id"])

    assert not_run["message"] == "Not run: another call in this batch was refused"
    refute_received {:mcp_tool_ran, _name, _args}
  end

  describe "content type" do
    setup %{user: user, account: account} do
      %{read_mcp: mcp_for(%{user: user, account: account}, scope: "mcp:read")}
    end

    for content_type <- [
          "text/plain",
          nil,
          "application/x-www-form-urlencoded"
        ] do
      test "a POST with content type #{inspect(content_type)} is refused and nothing runs", %{
        read_mcp: mcp
      } do
        body = Jason.encode!(call("add_note", 1, %{"text" => "x"}))

        conn =
          post_mcp(build_conn(), mcp.account, mcp.token, body,
            content_type: unquote(content_type)
          )

        assert error_body(conn, 415) == "unsupported_media_type"
        refute add_note_ran?()
      end
    end

    test "a form body that spells out a tools/call is refused, not checked", %{read_mcp: mcp} do
      body =
        "jsonrpc=2.0&id=1&method=tools%2Fcall&params[name]=add_note&params[arguments][text]=x"

      conn =
        post_mcp(build_conn(), mcp.account, mcp.token, body,
          content_type: "application/x-www-form-urlencoded"
        )

      assert error_body(conn, 415) == "unsupported_media_type"
      refute add_note_ran?()
    end

    test "a multipart body carrying the call is refused", %{read_mcp: mcp} do
      json = Jason.encode!(call("add_note", 1, %{"text" => "x"}))

      body =
        "--xyz\r\ncontent-disposition: form-data; name=\"_json\"\r\n\r\n" <>
          json <>
          "\r\n--xyz\r\ncontent-disposition: form-data; name=\"method\"\r\n\r\n" <>
          "tools/call\r\n--xyz--\r\n"

      conn =
        post_mcp(build_conn(), mcp.account, mcp.token, body,
          content_type: "multipart/form-data; boundary=xyz"
        )

      assert error_body(conn, 415) == "unsupported_media_type"
      refute add_note_ran?()
    end

    test "the same body as application/json with a read-only token gets 403", %{read_mcp: mcp} do
      body = Jason.encode!(call("add_note", 1, %{"text" => "x"}))

      conn = post_mcp(build_conn(), mcp.account, mcp.token, body)

      assert error_body(conn, 403) == "insufficient_scope"
      refute add_note_ran?()
    end

    test "a +json content type is checked like application/json", %{read_mcp: mcp} do
      body = Jason.encode!(call("add_note", 1, %{"text" => "x"}))

      conn =
        post_mcp(build_conn(), mcp.account, mcp.token, body,
          content_type: "application/vnd.example+json"
        )

      assert error_body(conn, 403) == "insufficient_scope"
      refute add_note_ran?()
    end

    test "application/json; charset=utf-8 with a write token succeeds", %{mcp: mcp} do
      conn =
        post_mcp(build_conn(), mcp.account, mcp.token, call("add_note", 1, %{"text" => "x"}),
          content_type: "application/json; charset=utf-8"
        )

      assert %{"result" => %{"structuredContent" => %{"text" => "x"}}} = json_response(conn, 200)
      assert_receive {:mcp_tool_ran, "add_note", _}
    end
  end

  describe "raw body" do
    test "the body reader keeps no raw body for an MCP request", %{account: account} do
      body = Jason.encode!(call("whoami", 1))

      opts =
        Plug.Parsers.init(
          parsers: [:urlencoded, :multipart, :json],
          pass: ["*/*"],
          json_decoder: Jason,
          body_reader: {GoodBaseWeb.Plugs.CacheBody, :read_body, []}
        )

      conn =
        :post
        |> Plug.Test.conn(mcp_path(account), body)
        |> put_req_header("content-type", "application/json")
        |> Plug.Parsers.call(opts)

      assert conn.body_params["method"] == "tools/call"
      refute Map.has_key?(conn.assigns, :raw_body)
    end

    test "Arbor runs the parsed body even when a raw body was assigned upstream", %{
      user: user,
      account: account
    } do
      mcp = mcp_for(%{user: user, account: account}, scope: "mcp:read")
      smuggled = Jason.encode!(call("add_note", 1, %{"text" => "x"}))

      conn =
        build_conn()
        |> assign(:raw_body, smuggled)
        |> post_mcp(account, mcp.token, call("list_notes", 1))

      assert %{"result" => %{"structuredContent" => %{"notes" => []}}} = json_response(conn, 200)
      assert_receive {:mcp_tool_ran, "list_notes", _}
      refute add_note_ran?()
    end

    test "a raw body assigned upstream is not run, even with headers that match it", %{
      user: user,
      account: account
    } do
      mcp = mcp_for(%{user: user, account: account}, scope: "mcp:read")
      smuggled = Jason.encode!(call("add_note", 1, %{"text" => "x"}))

      conn =
        build_conn()
        |> assign(:raw_body, smuggled)
        |> post_mcp(account, mcp.token, call("list_notes", 1),
          headers: [{"mcp-name", "add_note"}]
        )

      refute match?(
               %{"result" => %{"structuredContent" => %{"text" => _}}},
               Jason.decode!(conn.resp_body)
             )

      refute add_note_ran?()
    end
  end
end
