defmodule Notebook.PortableWireTest do
  use GoodBaseWeb.MCPCase, async: false

  alias GoodBase.{MCP, MCPEnv}
  alias GoodBase.MCPAppsFixtures, as: Fixtures

  @uri "ui://notes/board-v1.html"
  @clients Fixtures.load(:clients)

  setup :setup_mcp_account

  test "both protocols serve the registered board with and without Apps", %{mcp: mcp} do
    config = production_config()

    # Only supply the default when production omits it, replacing MCPCase's fixture server.
    endpoint = Keyword.put_new(config[MCP], :server, MCP.DefaultServer)
    assert endpoint[:enabled] == true
    assert endpoint[:server] == MCP.DefaultServer
    assert Keyword.get(endpoint, :middleware, []) == []
    assert Keyword.get(config, :extra_mcp_middleware, []) == []
    assert Keyword.get(config, :extra_mcp_extensions, []) == []

    MCPEnv.put_mcp_servers(endpoint)
    MCPEnv.put_extra_mcp_components(Keyword.get(config, :extra_mcp_components, []))
    assert Notebook.MCP.ShowBoardTools in MCP.components()

    matrix =
      for {protocol, version} <- @clients["protocolVersions"],
          {profile, caps} <- @clients["capabilities"],
          into: %{} do
        response = capture(protocol, mcp, caps)
        assert [%{"name" => "show_board"} = board, %{"name" => "whoami"}] = response.tools
        refute response.capabilities["extensions"]

        if profile == "apps" do
          assert board["_meta"]["ui"] == %{"resourceUri" => @uri}
          assert [%{"uri" => @uri}] = response.resources
        else
          refute board["_meta"]["ui"]
          refute board["_meta"]["ui/resourceUri"]
          assert response.resources == []
        end

        {"#{version}/#{profile}", response}
      end

    json = Jason.encode!(matrix, pretty: true)
    refute json =~ ~r/openai|chatgpt/i
    File.write!(System.fetch_env!("MCP_WIRE_OUTPUT"), json <> "\n")
  end

  defp production_config do
    dir = Path.expand("../../../../config", __DIR__)
    config = Config.Reader.read!(Path.join(dir, "config.exs"), env: :prod)
    runtime = Path.join(dir, "user_app.runtime.exs")

    if File.exists?(runtime) do
      overrides = Config.Reader.read!(runtime, env: :prod, imports: :disabled)
      Config.Reader.merge(config, overrides)[:goodbase]
    else
      config[:goodbase]
    end
  end

  defp capture("legacy", %{account: account, token: token}, caps) do
    session = legacy_session(mcp_path(account), token, caps)

    try do
      snapshot(session.initialize, fn method, params ->
        post_legacy_mcp(session, token, method, method, params)
        |> json_response(200)
        |> Map.fetch!("result")
      end)
    after
      assert delete_legacy_session(session, token).status == 204
    end
  end

  defp capture("modern", %{account: account, token: token}, caps) do
    send = fn method, params ->
      build_conn()
      |> post_mcp(account, token, request(method, method, params, caps))
      |> json_response(200)
      |> Map.fetch!("result")
    end

    snapshot(send.("server/discover", %{}), send)
  end

  defp snapshot(discovery, rpc) do
    result = rpc.("tools/call", %{"name" => "show_board", "arguments" => %{}})
    assert result["structuredContent"] == Fixtures.load(:results)["accountA"]["structuredContent"]
    assert [%{"type" => "text", "text" => text}] = result["content"]
    assert Jason.decode!(text) == result["structuredContent"]

    assert [%{"uri" => @uri, "text" => html} = view] =
             rpc.("resources/read", %{"uri" => @uri})["contents"]

    assert {:ok, ^html} = GoodBase.MCP.View.read(:notebook, "show_board")
    digest = :crypto.hash(:sha256, html) |> Base.encode16(case: :lower)

    %{
      capabilities: discovery["capabilities"],
      tools: rpc.("tools/list", %{})["tools"],
      resources: rpc.("resources/list", %{})["resources"],
      call: result,
      read: view |> Map.delete("text") |> Map.put("sha256", digest)
    }
  end
end
