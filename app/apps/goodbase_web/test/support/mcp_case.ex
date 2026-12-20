defmodule GoodBaseWeb.MCPCase do
  @moduledoc """
  Test case for calling an account's MCP endpoint over its Phoenix mount.

  `setup_mcp_account/1` creates a user, an account they own and an access
  token obtained through the real OAuth flow (authorize, consent, PKCE token
  exchange; see `GoodBaseWeb.OauthFlow`). `call_tool/3` sends one stateless
  MCP 2026-07-28 `tools/call` request and returns the tool's structured
  result. `post_mcp/5` sends any body and returns the conn.

  For MCP 2025-11-25, pass `mcp_path(account)` or `admin_mcp_path()` to
  `legacy_session/3`. Use `post_legacy_mcp/5` for each subsequent request
  and `delete_legacy_session/2` to close the session.

  Each module using this case serves `GoodBase.MCPFixtures.Server` (from
  apps/goodbase test support) for its duration, through
  `GoodBase.MCPEnv.put_mcp_server/1`, and the configured server again after.
  So it must be `async: false`, which it also needs to observe fixture tools
  through a registered process.
  """

  use ExUnit.CaseTemplate

  import ExUnit.Assertions
  import GoodBase.AccountsFixtures
  import Phoenix.ConnTest
  import Plug.Conn

  alias GoodBase.Oauth

  @endpoint GoodBaseWeb.Endpoint
  @protocol "2026-07-28"
  @legacy_protocol "2025-11-25"

  @type legacy_session :: %{
          path: String.t(),
          session_id: String.t(),
          protocol_version: String.t(),
          initialize: map()
        }

  using do
    quote do
      @endpoint GoodBaseWeb.Endpoint
      @moduletag :mcp
      @moduletag :oauth

      import GoodBase.AccountsFixtures
      import GoodBase.AuthorizationFixtures
      import GoodBaseWeb.MCPCase
      import Phoenix.ConnTest
      import Plug.Conn
    end
  end

  setup_all do
    GoodBase.MCPEnv.put_mcp_server(GoodBase.MCPFixtures.Server)
  end

  setup tags do
    if tags.async, do: raise("GoodBaseWeb.MCPCase tests must be async: false")
    GoodBase.DataCase.setup_sandbox(tags)
    :ok = Oauth.Provisioning.provision()
    :ok
  end

  @doc "Setup: a user, an account they own and a read+write token for it, as `mcp`."
  @spec setup_mcp_account(map()) :: map()
  def setup_mcp_account(_context) do
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)

    %{user: user, account: account, mcp: %{account: account, token: access_token(user, account)}}
  end

  @doc """
  Runs the OAuth flow as `user` for `account` and returns the access token.

  Options: `:scope` (default both MCP scopes).
  """
  @spec access_token(GoodBase.Accounts.User.t(), map(), keyword()) :: String.t()
  defdelegate access_token(user, account, opts \\ []), to: GoodBaseWeb.OauthFlow

  @doc """
  Runs the OAuth flow as `user` for `/admin/mcp` and returns the access token.

  Options: `:scope` (default both MCP scopes).
  """
  @spec admin_access_token(GoodBase.Accounts.User.t(), keyword()) :: String.t()
  defdelegate admin_access_token(user, opts \\ []), to: GoodBaseWeb.OauthFlow

  @doc "The MCP path of an account."
  @spec mcp_path(%{slug: String.t()}) :: String.t()
  def mcp_path(account), do: "/accounts/#{account.slug}/mcp"

  @doc "The superadmin MCP path."
  @spec admin_mcp_path() :: String.t()
  def admin_mcp_path, do: "/admin/mcp"

  @doc """
  A stateless MCP `tools/call` request for tool `name` with request id `id`.
  """
  @spec call(term(), term(), map()) :: map()
  def call(name, id, arguments \\ %{}) do
    request(id, "tools/call", %{"name" => name, "arguments" => arguments})
  end

  @doc "A stateless MCP request with no client capabilities."
  @spec request(term(), String.t(), map()) :: map()
  def request(id, method, params \\ %{}), do: request(id, method, params, %{})

  @doc "A stateless MCP request advertising `capabilities` for this message only."
  @spec request(term(), String.t(), map(), map()) :: map()
  def request(id, method, params, capabilities) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @protocol,
      "io.modelcontextprotocol/clientCapabilities" => capabilities
    }

    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => method,
      "params" => Map.put(params, "_meta", meta)
    }
  end

  @doc """
  POSTs `body` to `account`'s MCP endpoint with `token` as the bearer token
  and returns the conn.

  `body` is JSON-encoded unless it is already a binary. A nil token sends no
  `Authorization` header. For a single request the MCP request headers
  (`mcp-protocol-version`, `mcp-method`, `mcp-name`) are derived from the
  body, also when it is a binary holding JSON, so that a body Arbor reads
  passes its header checks.

  Options:

    * `:content_type` - the `content-type` header (default
      `"application/json"`); `nil` sends none.
    * `:headers` - extra request headers, put last.
  """
  @spec post_mcp(Plug.Conn.t(), map(), String.t() | nil, term(), keyword()) :: Plug.Conn.t()
  def post_mcp(conn, account, token, body, opts \\ []) do
    post_mcp_path(conn, mcp_path(account), token, body, opts)
  end

  @doc "Like `post_mcp/5`, targeting `/admin/mcp`."
  @spec post_admin_mcp(Plug.Conn.t(), String.t() | nil, term(), keyword()) :: Plug.Conn.t()
  def post_admin_mcp(conn, token, body, opts \\ []) do
    post_mcp_path(conn, admin_mcp_path(), token, body, opts)
  end

  defp post_mcp_path(conn, path, token, body, opts) do
    content_type = Keyword.get(opts, :content_type, "application/json")
    encoded = if is_binary(body), do: body, else: Jason.encode!(body)

    headers =
      [{"accept", "application/json, text/event-stream"}] ++
        content_type_header(content_type) ++
        bearer(token) ++ mcp_headers(body) ++ Keyword.get(opts, :headers, [])

    conn =
      Enum.reduce(headers, conn, fn {key, value}, conn -> put_req_header(conn, key, value) end)

    if content_type do
      post(conn, path, encoded)
    else
      post_without_content_type(conn, path, encoded)
    end
  end

  # Phoenix.ConnTest refuses a binary body without a content-type, so build
  # the test adapter conn here and call the endpoint the way it would.
  defp post_without_content_type(conn, path, body) do
    conn
    |> Plug.Adapters.Test.Conn.conn(:post, path, body)
    |> GoodBaseWeb.Endpoint.call(GoodBaseWeb.Endpoint.init([]))
    |> case do
      %Plug.Conn{state: :set} = conn -> send_resp(conn)
      conn -> conn
    end
  end

  defp content_type_header(nil), do: []
  defp content_type_header(value), do: [{"content-type", value}]

  defp bearer(nil), do: []
  defp bearer(token), do: [{"authorization", "Bearer " <> token}]

  defp mcp_headers(%{"method" => method} = body) when is_binary(method) do
    name =
      case body do
        %{"method" => method_name, "params" => %{"name" => name}}
        when method_name in ["tools/call", "prompts/get"] and is_binary(name) ->
          [{"mcp-name", name}]

        %{"method" => "resources/read", "params" => %{"uri" => uri}} when is_binary(uri) ->
          [{"mcp-name", uri}]

        _other ->
          []
      end

    [{"mcp-protocol-version", @protocol}, {"mcp-method", method}] ++ name
  end

  defp mcp_headers(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> mcp_headers(decoded)
      _other -> []
    end
  end

  defp mcp_headers(_body), do: []

  @doc "POSTs only the legacy initialize request, returning the conn even on failure."
  @spec legacy_initialize(String.t(), String.t(), map()) :: Plug.Conn.t()
  def legacy_initialize(path, token, capabilities) do
    body = %{
      "jsonrpc" => "2.0",
      "id" => "initialize",
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => @legacy_protocol,
        "clientInfo" => %{"name" => "goodbase-test", "version" => "1.0"},
        "capabilities" => capabilities
      }
    }

    post(legacy_conn(token), path, Jason.encode!(body))
  end

  @doc "Negotiates a legacy session, sends initialized and retains the discovery result."
  @spec legacy_session(String.t(), String.t(), map()) :: legacy_session()
  def legacy_session(path, token, capabilities \\ %{}) do
    conn = legacy_initialize(path, token, capabilities)
    assert %{"result" => %{"protocolVersion" => version} = result} = json_response(conn, 200)
    assert version == @legacy_protocol
    assert [id] = get_resp_header(conn, "mcp-session-id")
    assert id != ""

    session = %{path: path, session_id: id, protocol_version: version, initialize: result}
    notification = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}
    assert post(legacy_conn(token, session), path, Jason.encode!(notification)).status == 202
    session
  end

  @doc "Sends a request on a negotiated session without modern headers or per-message capabilities."
  @spec post_legacy_mcp(legacy_session(), String.t(), term(), String.t(), map()) :: Plug.Conn.t()
  def post_legacy_mcp(session, token, id, method, params \\ %{}) do
    body = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}
    post(legacy_conn(token, session), session.path, Jason.encode!(body))
  end

  @doc "Terminates a legacy session and returns the DELETE conn."
  @spec delete_legacy_session(legacy_session(), String.t()) :: Plug.Conn.t()
  def delete_legacy_session(session, token) do
    delete(legacy_conn(token, session), session.path)
  end

  defp legacy_conn(token) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("content-type", "application/json")
  end

  defp legacy_conn(token, session) do
    legacy_conn(token)
    |> put_req_header("mcp-session-id", session.session_id)
    |> put_req_header("mcp-protocol-version", session.protocol_version)
  end

  @doc """
  Calls a tool as `mcp` (`%{account: account, token: token}`) and returns its
  structured content. Fails the test on any other response, including a tool
  error.
  """
  @spec call_tool(map(), String.t(), map()) :: map()
  def call_tool(mcp, name, arguments \\ %{}) do
    conn = post_mcp(build_conn(), mcp.account, mcp.token, call(name, 1, arguments))
    extract_structured_content(conn, name)
  end

  @doc """
  Calls an admin tool on `/admin/mcp` with `token` and returns its structured
  content. Fails on any other response, including a tool error.
  """
  @spec call_admin_tool(String.t(), String.t(), map()) :: map()
  def call_admin_tool(token, name, arguments \\ %{}) do
    conn = post_admin_mcp(build_conn(), token, call(name, 1, arguments))
    extract_structured_content(conn, name)
  end

  defp extract_structured_content(conn, name) do
    body = json_response(conn, 200)

    assert %{"result" => %{"structuredContent" => content} = result} = body
    refute result["isError"], "tool #{name} failed: #{inspect(result)}"
    content
  end
end
