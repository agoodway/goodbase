defmodule GoodBaseWeb.MCP.AuthPlug do
  @moduledoc """
  The MCP endpoint of one account: `/accounts/:account_slug/mcp`.

  Every request except a CORS preflight is checked, in this order:

    1. A bearer token is present. Otherwise 401 `invalid_request`.
    2. The token is valid, bound to this account's MCP URL, and its user
       exists. Otherwise 401 `invalid_token`. The token is an OAuth access
       token, or an API key (`GoodBase.Accounts.ApiKey`) of this account that
       is active and unexpired; a key's `mcp:read` and `mcp:write` scopes
       stand for the OAuth scopes below.
    3. The user may connect to the account over MCP
       (`GoodBase.MCP.connect_scope/2`, and for an API key
       `GoodBase.MCP.api_key_scope/2`, which also needs `api_keys:use`).
       Otherwise the 404 an unknown account gets.
    4. A POST body was decoded as JSON by `Plug.Parsers`. Otherwise 415.
    5. The token's OAuth scopes cover the request
       (`GoodBase.MCP.Policy.authorize_scopes/3`). Otherwise 403
       `insufficient_scope`.
    6. Every tool called has an access rule, every resource read is of a
       declared view or a skill file, and no method is a prompt or task
       method (`GoodBase.MCP.Policy.authorize_methods/2`). Otherwise a
       JSON-RPC error (`-32602` unknown tool, `-32002` resource not found,
       `-32601` method not found), and nothing runs.
    7. The member's roles hold the permission of every tool called
       (`GoodBase.MCP.Policy.authorize_permissions/3`). Otherwise a JSON-RPC
       error, and no call runs.

  Each JSON-RPC message of an authorized request emits
  `[:goodbase, :mcp, :request]` before it is dispatched, with
  `%{system_time: integer}` and the metadata `:account_id`, `:user_id`,
  `:client_id` (nil for an API key), `:method`, `:name` (the tool or
  resource URI, or nil), `:rpc_id`, and the OpenTelemetry
  `gen_ai.conversation.id` and `gen_ai.tool.call.id` an agent sent in
  `params._meta`, as `:conversation_id` and `:tool_call_id` (nil when
  absent or not a string). `GoodBaseWeb.DebugLog.MCPHandler` stores them.

  Browser session cookies are never accepted. Permissions are read from the
  database on every request, so a role change applies to the next call.

  An authorized request is handed to `Arbor.MCP.HttpPlug` with a
  `GoodBase.MCP.Context` as its application context. The user is the
  request's principal and the account its tenant, so MCP sessions and stored
  tasks cannot be shared between users or accounts.

  Runs after `GoodBaseWeb.MCP.LoadAccount`.
  """

  @behaviour Plug

  import Plug.Conn

  alias Arbor.MCP.HttpPlug
  alias Arbor.MCP.Server.AuthInfo
  alias Boruta.Oauth.Authorization.AccessToken
  alias GoodBase.Accounts
  alias GoodBase.Accounts.{ApiKey, User}
  alias GoodBase.MCP
  alias GoodBase.MCP.{Context, Policy}
  alias GoodBase.Oauth
  alias GoodBase.Oauth.TokenResource
  alias GoodBase.RateLimit
  alias GoodBaseWeb.MCP.Error
  alias Plug.Conn.Utils, as: ConnUtils

  @impl Plug
  def init(opts) do
    mode = Keyword.get(opts, :mode, :account)

    unless mode in [:account, :admin] do
      raise ArgumentError, "GoodBaseWeb.MCP.AuthPlug :mode must be :account or :admin"
    end

    mode
  end

  @impl Plug
  def call(conn, :admin) do
    if MCP.admin_enabled?() do
      call_mode(conn, :admin)
    else
      Error.not_found(conn)
    end
  end

  def call(conn, :account), do: call_mode(conn, :account)

  defp call_mode(%Plug.Conn{method: "OPTIONS"} = conn, mode),
    do: conn |> assign(:mcp_mode, mode) |> dispatch(mode)

  defp call_mode(conn, mode),
    do: conn |> assign(:mcp_mode, mode) |> authorize_bearer(mode)

  @doc "Resolver `Arbor.MCP.HttpPlug` calls for the per-request context of tool handlers."
  @spec application_context(Plug.Conn.t()) :: Context.t() | nil
  def application_context(conn), do: conn.assigns[:mcp_scope]

  @doc "The request's principal: the user's id. Called by `Arbor.MCP.HttpPlug`."
  @spec principal_id(Plug.Conn.t(), term(), term()) :: String.t() | nil
  def principal_id(conn, _request, _claims), do: scope_id(conn, :user)

  @doc "The request's tenant: the account's id, or `\"admin\"` for `/admin/mcp`."
  @spec tenant_id(Plug.Conn.t(), term(), term()) :: String.t() | nil
  def tenant_id(conn, _request, _claims) do
    case conn.assigns[:mcp_scope] do
      %Context{scope: %{account: %{id: id}}} -> id
      %Context{} -> "admin"
      nil -> nil
    end
  end

  defp scope_id(conn, key) do
    case conn.assigns[:mcp_scope] do
      %Context{scope: scope} -> scope |> Map.fetch!(key) |> Map.fetch!(:id)
      nil -> nil
    end
  end

  defp authorize_bearer(conn, mode) do
    case bearer_token(conn) do
      {:ok, value} ->
        if mode == :account and ApiKey.token_format?(value),
          do: authorize_api_key(conn, value),
          else: authorize_oauth(conn, mode, value)

      :missing ->
        Error.unauthorized(conn, "invalid_request", "A bearer access token is required.")
    end
  end

  defp authorize_api_key(conn, value) do
    account = conn.assigns.mcp_account

    case Accounts.verify_api_token(value) do
      {:ok, %ApiKey{account_user: %{account_id: account_id}} = api_key}
      when account_id == account.id ->
        Accounts.touch_api_key(api_key)
        scopes = Policy.granted(Enum.join(api_key.scopes, " "))

        authorize_member(
          conn,
          :account,
          fn -> MCP.api_key_scope(api_key, account) end,
          nil,
          %AuthInfo{
            token: value,
            subject: api_key.account_user.user_id,
            scopes: scopes,
            expires_at: api_key.expires_at && DateTime.to_unix(api_key.expires_at),
            audience: Oauth.account_mcp_url(account.slug)
          }
        )

      _invalid ->
        invalid_token(conn)
    end
  end

  defp authorize_oauth(conn, mode, value) do
    resource = resource_url(conn, mode)

    with {:ok, token} <- AccessToken.authorize(value: value),
         true <- TokenResource.matches_value?(value, resource),
         %User{} = user <- Accounts.get_user(token.sub) do
      client_id = token.client && token.client.id
      connect = fn -> connect_user(conn, mode, user) end

      authorize_member(conn, mode, connect, client_id, %AuthInfo{
        token: value,
        client_id: client_id,
        subject: token.sub,
        scopes: Policy.granted(token.scope),
        expires_at: token.expires_at,
        audience: resource
      })
    else
      _invalid -> invalid_token(conn)
    end
  end

  defp invalid_token(conn),
    do: Error.unauthorized(conn, "invalid_token", "The access token is invalid or expired.")

  defp resource_url(conn, :account), do: Oauth.account_mcp_url(conn.assigns.mcp_account.slug)
  defp resource_url(_conn, :admin), do: Oauth.admin_mcp_url()

  defp connect_user(conn, :account, user), do: MCP.connect_scope(user, conn.assigns.mcp_account)
  defp connect_user(_conn, :admin, user), do: MCP.connect_admin_scope(user)

  defp authorize_member(conn, mode, connect, client_id, auth_info) do
    granted = auth_info.scopes
    rules = Policy.rules(mode)

    with {:ok, scope} <- connect(conn, connect),
         :ok <- check_rate_limit(conn, mode, scope),
         {:ok, body} <- request_body(conn),
         :ok <- authorize_scopes(conn, rules, body, granted),
         :ok <- authorize_methods(conn, rules, body),
         :ok <- authorize_permissions(conn, rules, body, scope) do
      emit_requests(body, scope, client_id)

      conn
      |> assign(:mcp_scope, %Context{scope: scope, oauth_scopes: granted})
      |> assign(:mcp_token_client_id, client_id)
      |> HttpPlug.put_auth_info(auth_info)
      |> dispatch(mode)
    else
      {:halt, conn} -> conn
    end
  end

  defp connect(conn, connect) do
    case connect.() do
      {:ok, scope} -> {:ok, scope}
      {:error, :unauthorized} -> {:halt, Error.not_found(conn)}
    end
  end

  defp check_rate_limit(conn, :account, scope) do
    key = "#{scope.account.id}:#{scope.user.id}"

    case RateLimit.check(:mcp, key, account_id: scope.account.id) do
      {:allow, _count} -> :ok
      {:deny, retry_after_ms} -> {:halt, Error.too_many_requests(conn, retry_after_ms)}
    end
  end

  defp check_rate_limit(conn, :admin, scope) do
    key = "admin:#{scope.user.id}"

    case RateLimit.check(:mcp, key) do
      {:allow, _count} -> :ok
      {:deny, retry_after_ms} -> {:halt, Error.too_many_requests(conn, retry_after_ms)}
    end
  end

  # The body the policy checks must be the body Arbor dispatches. Arbor reads
  # the raw body itself unless Plug.Parsers consumed it, and when it was
  # consumed it re-encodes `body_params` only for a JSON content type
  # (Arbor.MCP.HttpPlug, read_or_cached_body/2 and parsed_json_body/2). So a
  # POST passes only when Plug.Parsers decoded it as JSON, which it does for
  # exactly the content types Arbor's json_request?/1 accepts; anything else
  # (text/plain, a form, no content type) is refused here.
  defp request_body(%Plug.Conn{method: "POST"} = conn) do
    if parsed_as_json?(conn),
      do: {:ok, conn.body_params},
      else: {:halt, Error.unsupported_media_type(conn)}
  end

  # Arbor reads no body for any other method.
  defp request_body(_conn), do: {:ok, nil}

  defp parsed_as_json?(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}}), do: false

  defp parsed_as_json?(conn) do
    case ConnUtils.content_type(List.first(get_req_header(conn, "content-type"), "")) do
      {:ok, "application", subtype, _params} ->
        subtype == "json" or String.ends_with?(subtype, "+json")

      _other ->
        false
    end
  end

  defp authorize_scopes(conn, rules, body, granted) do
    case Policy.authorize_scopes(rules, body, granted) do
      :ok -> :ok
      {:error, missing} -> {:halt, Error.insufficient_scope(conn, missing)}
    end
  end

  defp authorize_methods(conn, rules, body) do
    case Policy.authorize_methods(rules, body) do
      :ok -> :ok
      {:error, refusals} -> {:halt, Error.rpc_refused(conn, refusals)}
    end
  end

  defp authorize_permissions(conn, rules, body, scope) do
    case Policy.authorize_permissions(rules, body, scope) do
      :ok -> :ok
      {:error, refusals} -> {:halt, Error.permission_denied(conn, refusals)}
    end
  end

  defp emit_requests(body, scope, client_id) do
    account_id = scope.account && scope.account.id
    base = %{account_id: account_id, user_id: scope.user.id, client_id: client_id}

    requests =
      case Policy.unwrap(body) do
        {:batch, members} -> members
        {:single, request} -> [request]
      end

    for %{"method" => method} = request <- requests, is_binary(method) do
      params = if is_map(request["params"]), do: request["params"], else: %{}
      meta = if is_map(params["_meta"]), do: params["_meta"], else: %{}

      :telemetry.execute(
        [:goodbase, :mcp, :request],
        %{system_time: System.system_time()},
        Map.merge(base, %{
          method: method,
          name: string(params["name"] || params["uri"]),
          rpc_id: request["id"],
          conversation_id: string(meta["gen_ai.conversation.id"]),
          tool_call_id: string(meta["gen_ai.tool.call.id"])
        })
      )
    end

    :ok
  end

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: nil

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> value] when value != "" -> {:ok, String.trim(value)}
      ["bearer " <> value] when value != "" -> {:ok, String.trim(value)}
      _other -> :missing
    end
  end

  # The router matches the full path, so move it into `script_name` the way
  # `forward` would. Arbor then sees the mount root and names the endpoint
  # after this account's URL.
  #
  # Arbor prefers `assigns.raw_body` to the parsed body when it is set
  # (Arbor.MCP.HttpPlug, read_or_cached_body/2). Nothing upstream may decide
  # the body Arbor runs other than the `body_params` checked above, so it is
  # dropped.
  defp dispatch(conn, mode) do
    mounted = %{
      conn
      | script_name: conn.script_name ++ conn.path_info,
        path_info: [],
        assigns: Map.delete(conn.assigns, :raw_body)
    }

    HttpPlug.call(mounted, http_opts(mode))
  end

  defp http_opts(mode) do
    config = Application.get_env(:goodbase, GoodBase.MCP, [])
    cache_key = {__MODULE__, mode}

    case :persistent_term.get(cache_key, nil) do
      {^config, opts} ->
        opts

      _stale ->
        opts = build(config, mode)
        :persistent_term.put(cache_key, {config, opts})
        opts
    end
  end

  defp build(config, mode) do
    runtime = if mode == :admin, do: MCP.AdminRuntime, else: MCP.Runtime

    HttpPlug.init(
      runtime: runtime,
      path: "/mcp",
      protocol_mode: :prefer_modern,
      allowed_hosts: Keyword.get(config, :allowed_hosts, :any),
      allowed_origins: Keyword.get(config, :allowed_origins, []),
      handler_opts: &__MODULE__.application_context/1,
      principal_id: &__MODULE__.principal_id/3,
      tenant_id: &__MODULE__.tenant_id/3
    )
  end
end
