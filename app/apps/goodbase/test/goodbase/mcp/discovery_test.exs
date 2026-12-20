defmodule GoodBase.MCP.DiscoveryTest do
  use ExUnit.Case, async: true

  @moduletag :mcp

  import Plug.Conn, only: [put_req_header: 3]

  alias Arbor.MCP.HttpPlug
  alias Arbor.MCP.Server.Runtime
  alias GoodBase.Accounts.Scope
  alias GoodBase.MCP.{Context, DefaultAdminServer, DefaultServer, Discovery}

  @reader %Context{scope: %Scope{}, oauth_scopes: ["mcp:read"]}
  @ui %{
    "extensions" => %{
      "io.modelcontextprotocol/ui" => %{"mimeTypes" => ["text/html;profile=mcp-app"]}
    }
  }
  @identity %{"example.org/identity" => %{"tool" => "whoami"}}

  test "mounted initialize selects with the caller and the capabilities being negotiated" do
    runtime = mount(DefaultServer, :account)

    params = %{
      "protocolVersion" => "2025-11-25",
      "clientInfo" => %{"name" => "probe", "version" => "1"},
      "capabilities" => @ui
    }

    result = post(runtime, @reader, "initialize", params, [])

    assert_received {:select, :account, @reader, @ui}
    refute_received {:select, _, _, _}
    assert result["protocolVersion"] == "2025-11-25"
    assert result["serverInfo"]["name"] == "goodbase"
    assert result["instructions"] == DefaultServer.__server_instructions__()
    assert result["capabilities"]["tools"] == %{"listChanged" => true}
    assert result["capabilities"]["extensions"] == @identity

    anonymous = post(runtime, nil, "initialize", params, [])
    refute_received {:select, _, _, _}
    refute Map.has_key?(anonymous["capabilities"], "extensions")
  end

  test "mounted server/discover uses the bound audience and each message's caller and profile" do
    runtime = mount(DefaultAdminServer, :admin)
    result = discover(runtime, @reader, @ui)

    assert_received {:select, :admin, @reader, @ui}
    assert result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"] == "goodbase-admin"
    assert result["instructions"] == DefaultAdminServer.__server_instructions__()
    assert result["capabilities"]["tools"] == %{"listChanged" => true}
    assert result["capabilities"]["extensions"] == @identity

    writer = %Context{scope: %Scope{}, oauth_scopes: ["mcp:write"]}
    restricted = discover(runtime, writer, %{})
    assert_received {:select, :admin, ^writer, capabilities}
    assert capabilities == %{}
    refute_received {:select, _, _, _}
    refute Map.has_key?(restricted["capabilities"], "extensions")
  end

  test "no caller or failed selection leaves the base discovery intact" do
    runtime = mount(DefaultServer, :account)
    anonymous = discover(runtime, nil, @ui)
    refute_received {:select, _, _, _}
    refute Map.has_key?(anonymous["capabilities"], "extensions")

    unavailable = %Context{scope: %Scope{}}
    assert discover(runtime, unavailable, @ui) == anonymous
    assert_received {:select, :account, ^unavailable, @ui}
  end

  test "merges extensions without replacing existing capabilities or discovery metadata" do
    base = %{
      "extensions" => %{"example.org/base" => %{}},
      "resources" => %{"subscribe" => true},
      "prompts" => %{}
    }

    result = %{"capabilities" => base, "ttlMs" => 0, "cacheScope" => "private"}
    request = %{method: "server/discover", context: %{application_context: nil}}

    opts = %{
      options(:account)
      | extensions: fn names ->
          assert names == MapSet.new()
          %{"example.org/static" => %{}}
        end
    }

    next = fn ^request ->
      send(self(), :called)
      {:ok, result}
    end

    assert {:ok, merged} = Discovery.call(request, next, opts)
    assert merged == put_in(result, ["capabilities", "extensions", "example.org/static"], %{})
    assert_received :called
    refute_received :called
  end

  test "passes errors, unrelated requests and notifications through once without selecting" do
    error = {:error, %{"code" => -32_602, "message" => "Invalid parameters"}}

    for {method, response} <- [
          {"initialize", error},
          {"server/discover", error},
          {"tools/list", {:ok, %{"capabilities" => %{}}}},
          {"notifications/initialized", :noreply}
        ] do
      request = %{method: method, context: %{application_context: @reader}}

      next = fn ^request ->
        send(self(), :called)
        response
      end

      assert Discovery.call(request, next, options(:account)) == response
      assert_received :called
      refute_received :called
      refute_received {:select, _, _, _}
    end
  end

  defp mount(handler, audience) do
    start_supervised!(
      {Runtime,
       transport: :mounted_http, handler: handler, middleware: [{Discovery, options(audience)}]}
    )
  end

  defp options(audience) do
    test = self()

    select = fn audience, context, capabilities ->
      send(test, {:select, audience, context, capabilities})

      case context.oauth_scopes do
        ["mcp:read"] ->
          {:ok, %{tools: [%{name: "whoami", inputSchema: %{type: "object"}}], resources: []}}

        ["mcp:write"] ->
          {:ok, %{tools: [], resources: []}}

        [] ->
          {:error, :unavailable}
      end
    end

    extensions = fn names -> if MapSet.member?(names, "whoami"), do: @identity, else: %{} end
    %{audience: audience, select: select, extensions: extensions}
  end

  defp discover(runtime, context, capabilities) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => capabilities
    }

    headers = [{"mcp-method", "server/discover"}, {"mcp-protocol-version", "2026-07-28"}]
    post(runtime, context, "server/discover", %{"_meta" => meta}, headers)
  end

  defp post(runtime, context, method, params, headers) do
    opts =
      HttpPlug.init(
        runtime: runtime,
        protocol_mode: :prefer_modern,
        handler_opts: fn _ -> context end
      )

    body = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})

    conn =
      Plug.Test.conn(:post, "/mcp", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    conn = Enum.reduce(headers, conn, fn {k, v}, conn -> put_req_header(conn, k, v) end)
    response = HttpPlug.call(conn, opts)
    assert response.status == 200, response.resp_body
    assert %{"id" => 1, "result" => result} = Jason.decode!(response.resp_body)
    result
  end
end
