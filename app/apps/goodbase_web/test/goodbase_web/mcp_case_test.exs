defmodule GoodBaseWeb.MCPCaseTest do
  use GoodBaseWeb.MCPCase, async: false

  alias GoodBase.MCPAppsFixtures, as: Fixtures
  alias GoodBase.MCPEnv

  test "modern capabilities belong only to the request that supplied them" do
    clients = Fixtures.load(:clients)
    key = "io.modelcontextprotocol/clientCapabilities"

    for profile <- ~w(apps wrongMime) do
      caps = Map.fetch!(clients["capabilities"], profile)
      meta = request(1, "tools/list", %{}, caps)["params"]["_meta"]
      assert meta[key] == caps

      assert meta["io.modelcontextprotocol/protocolVersion"] ==
               clients["protocolVersions"]["modern"]

      assert request(2, "tools/list", %{})["params"]["_meta"][key] == %{}
    end
  end

  test "both mounts reuse and delete negotiated sessions without modern request metadata" do
    %{mcp: mcp} = setup_mcp_account(%{})
    MCPEnv.put_mcp_servers(server: Fixtures.Server, admin_server: Fixtures.AdminServer)
    clients = Fixtures.load(:clients)
    admin_token = admin_access_token(superadmin_fixture())

    for {path, token} <- [{mcp_path(mcp.account), mcp.token}, {admin_mcp_path(), admin_token}] do
      session = legacy_session(path, token, clients["capabilities"]["apps"])
      assert session.protocol_version == clients["protocolVersions"]["legacy"]

      for id <- [1, 2] do
        params = %{"name" => "whoami", "arguments" => %{}}
        conn = post_legacy_mcp(session, token, id, "tools/call", params)
        assert %{"id" => ^id, "result" => %{"structuredContent" => _}} = json_response(conn, 200)
        assert conn.body_params["params"] == params
        assert get_req_header(conn, "mcp-session-id") == [session.session_id]
        assert get_req_header(conn, "mcp-protocol-version") == [session.protocol_version]
        assert get_req_header(conn, "mcp-method") == []
        assert get_req_header(conn, "mcp-name") == []
      end

      assert delete_legacy_session(session, token).status == 204
      assert post_legacy_mcp(session, token, 3, "tools/list").status == 404
    end
  end
end
