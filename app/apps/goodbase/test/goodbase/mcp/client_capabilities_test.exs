defmodule GoodBase.MCP.ClientCapabilitiesTest do
  use ExUnit.Case, async: true

  import Plug.Conn

  alias Arbor.MCP.{Apps, HttpPlug, SessionManager}
  alias Arbor.MCP.Server.Runtime
  alias GoodBase.MCP.ClientCapabilities

  @moduletag :mcp
  @modern "2026-07-28"
  @legacy "2025-11-25"
  @apps Apps.put_capability(%{"roots" => %{"listChanged" => true}})
  @text %{"extensions" => %{"io.modelcontextprotocol/ui" => %{"mimeTypes" => ["text/plain"]}}}

  defmodule Probe do
    use Arbor.MCP.Server.Handler

    @impl true
    def handle_initialize(%{"clientInfo" => %{"name" => "refused"}}, state),
      do: {:error, %{"code" => -32_602, "message" => "Refused"}, state}

    def handle_initialize(_params, state),
      do: {:ok, %{serverInfo: %{name: "probe", version: "1"}, capabilities: %{tools: %{}}}, state}

    @impl true
    def handle_list_tools(_cursor, state) do
      profile = ClientCapabilities.current()

      tool = %{
        name: "probe",
        inputSchema: %{type: "object"},
        _meta: %{"example.org/profile" => profile}
      }

      {:ok, [tool], nil, state}
    end
  end

  test "modern requests alternate profiles independently of a live legacy session" do
    plug = mount()
    session = initialize(plug, @apps)

    for {caps, id} <- Enum.with_index([@text, @apps, %{}, @apps, %{}], 1) do
      assert profile(modern(plug, id, caps)) == caps
    end

    assert profile(list(plug, session, 2)) == @apps
    assert ClientCapabilities.current() == %{}
  end

  test "malformed modern capabilities still receive Arbor's metadata error" do
    conn = modern(mount(), 1, [])
    assert %{"error" => %{"code" => -32_602}} = Jason.decode!(conn.resp_body)
  end

  test "interleaved legacy sessions of one principal keep their own initialization" do
    plug = mount()
    apps = initialize(plug, @apps)
    text = initialize(plug, @text)
    empty = initialize(plug, %{})

    assert profile(list(plug, apps, 2)) == @apps
    assert profile(list(plug, text, 2)) == @text
    assert profile(list(plug, empty, 2)) == %{}
    assert profile(list(plug, apps, 3)) == @apps
  end

  test "an unsuccessful initialization issues no session and cannot seed later calls" do
    plug = mount()
    failed = post(plug, init_request(@apps, "refused"), [])
    assert %{"error" => _} = Jason.decode!(failed.resp_body)
    assert get_resp_header(failed, "mcp-session-id") == []
    assert profile(list(plug, initialize(plug, %{}), 2)) == %{}
  end

  test "DELETE retires the profile even if the service reissues the same wire id" do
    plug = mount()
    session = initialize(plug, @apps)
    assert profile(list(plug, session, 2)) == @apps

    assert Plug.Test.conn(:delete, "/mcp")
           |> dispatch(plug, headers(session))
           |> Map.fetch!(:status) == 204

    assert_retired(plug, session)
  end

  test "the mounted session service expires idle profiles" do
    # Arbor also uses the session TTL as a deadline for the initialization response.
    ttl = 2_000
    plug = mount(services: [sessions: [options: [session_ttl_ms: ttl]]])
    session = initialize(plug, @apps)
    assert profile(list(plug, session, 2)) == @apps

    Process.send_after(self(), :past_ttl, ttl + 1)
    assert_receive :past_ttl, ttl + 1_000
    assert_retired(plug, session)
  end

  test "a new runtime with the same middleware cannot inherit a profile" do
    middleware = ClientCapabilities.middleware()
    plug = mount(middleware: [middleware])
    session = initialize(plug, @apps)
    assert profile(list(plug, session, 2)) == @apps

    stop_supervised!(Runtime)
    assert_retired(mount(middleware: [middleware]), session)
  end

  test "without lifecycle middleware legacy calls fall back to text" do
    plug = mount(middleware: [])
    assert profile(list(plug, initialize(plug, @apps), 2)) == %{}
    assert profile(modern(plug, 1, @apps)) == @apps
  end

  test "legacy profiles over the retention budget fall back to text" do
    plug = mount()
    large = Map.put(@apps, "experimental", %{"data" => String.duplicate("a", 65_536)})
    assert profile(list(plug, initialize(plug, large), 2)) == %{}
  end

  test "a full cache falls back to text and reclaims retired profiles without evicting live ones" do
    plug = mount(services: [sessions: [options: [max_sessions: 260]]])
    live = initialize(plug, @apps)
    peers = for _ <- 1..255, do: initialize(plug, @text)
    assert profile(list(plug, List.last(peers), 2)) == @text
    overflow = initialize(plug, @apps)
    assert profile(list(plug, overflow, 2)) == %{}

    for id <- peers do
      assert dispatch(Plug.Test.conn(:delete, "/mcp"), plug, headers(id)).status == 204
    end

    for _ <- 1..2 do
      id = initialize(plug, @text)
      assert profile(list(plug, id, 2)) == @text
      assert dispatch(Plug.Test.conn(:delete, "/mcp"), plug, headers(id)).status == 204
    end

    assert profile(list(plug, live, 2)) == @apps
    assert profile(list(plug, overflow, 3)) == %{}
    assert profile(list(plug, initialize(plug, @apps), 2)) == @apps
  end

  defp mount(opts \\ []) do
    opts = Keyword.put_new_lazy(opts, :middleware, fn -> [ClientCapabilities.middleware()] end)
    runtime = start_supervised!({Runtime, [handler: Probe, transport: :mounted_http] ++ opts})

    HttpPlug.init(
      runtime: runtime,
      path: "/mcp",
      protocol_mode: :prefer_modern,
      allowed_hosts: :any,
      principal_id: "one-user",
      tenant_id: "one-account"
    )
  end

  defp assert_retired(plug, session) do
    assert list(plug, session, 3).status == 404

    # Force an epoch change with an identical ID. The HTTP transport itself
    # normally generates random IDs, which would mask stale cache hits.
    {:ok, service} = Runtime.service(plug.runtime, :sessions)
    identity = %{principal_id: "one-user", tenant_id: "one-account", transport_endpoint: "/mcp"}
    assert {:ok, _lease} = SessionManager.create_session(service, identity, session_id: session)
    assert initialize(plug, %{}, headers(session)) == session
    assert profile(list(plug, session, 2)) == %{}
  end

  defp initialize(plug, caps, initial_headers \\ []) do
    conn = post(plug, init_request(caps, "client"), initial_headers)
    assert %{"result" => %{"protocolVersion" => @legacy}} = Jason.decode!(conn.resp_body)
    assert [session] = get_resp_header(conn, "mcp-session-id")
    notification = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}
    assert post(plug, notification, headers(session)).status == 202
    session
  end

  defp init_request(caps, name) do
    rpc(1, "initialize", %{
      "clientInfo" => %{"name" => name, "version" => "1"},
      "protocolVersion" => @legacy,
      "capabilities" => caps
    })
  end

  defp modern(plug, id, caps) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @modern,
      "io.modelcontextprotocol/clientCapabilities" => caps
    }

    post(plug, rpc(id, "tools/list", %{"_meta" => meta}), [
      {"mcp-protocol-version", @modern},
      {"mcp-method", "tools/list"}
    ])
  end

  defp headers(session), do: [{"mcp-session-id", session}, {"mcp-protocol-version", @legacy}]

  defp list(plug, session, id), do: post(plug, rpc(id, "tools/list", %{}), headers(session))

  defp rpc(id, method, params),
    do: %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

  defp post(plug, request, headers) do
    Plug.Test.conn(:post, "/mcp", Jason.encode!(request))
    |> put_req_header("content-type", "application/json")
    |> dispatch(plug, headers)
  end

  defp dispatch(conn, plug, headers) do
    headers
    |> Enum.reduce(conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
    |> put_req_header("accept", "application/json, text/event-stream")
    |> HttpPlug.call(plug)
  end

  defp profile(conn) do
    assert conn.status == 200

    assert %{"result" => %{"tools" => [%{"_meta" => %{"example.org/profile" => caps}}]}} =
             Jason.decode!(conn.resp_body)

    caps
  end
end
