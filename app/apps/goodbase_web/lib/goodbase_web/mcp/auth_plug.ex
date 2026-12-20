defmodule GoodBaseWeb.MCP.AuthPlug do
  @moduledoc """
  The MCP endpoint of one account: `/accounts/:account_slug/mcp`.

  Every request except a CORS preflight is checked, in this order:

    1. A bearer token is present. Otherwise 401 `invalid_request`.
    2. The token is accepted by `GoodBase.Credentials.authenticate_bearer/2`.
       It is a person's OAuth access token bound to this account's MCP URL, or
       the API key of a service account of this account, whose `mcp:read` and
       `mcp:write` scopes stand for the OAuth scopes below. Otherwise 401
       `invalid_token`, or 503 when the database could not answer.
    3. A person may connect to the account over MCP
       (`GoodBase.MCP.connect_scope/2`). A service account does not hold
       `mcp:connect` itself, but the account's allowed permissions must
       include it. Otherwise the 404 an unknown account gets.
    4. A POST body was decoded as JSON by `Plug.Parsers`. Otherwise 415.
    5. The token's OAuth scopes cover the request
       (`GoodBase.MCP.Policy.authorize_scopes/3`). Otherwise 403
       `insufficient_scope`.
    6. Every tool called has an access rule, every resource read is of a
       declared view or a skill file, and no method is a prompt or task
       method (`GoodBase.MCP.Policy.authorize_methods/2`). Otherwise a
       JSON-RPC error (`-32602` unknown tool, `-32002` resource not found,
       `-32601` method not found), and nothing runs.
    7. The member's roles, or the service account, hold the permission of
       every tool called (`GoodBase.MCP.Policy.authorize_calls/3`). A service
       account also needs the tool to accept service accounts. Otherwise a
       JSON-RPC error, and no call runs.

  `/admin/mcp` accepts only a superadmin's OAuth token bound to its URL. An
  API key counts as used once all these checks pass.

  Each JSON-RPC message of an authorized request emits
  `[:goodbase, :mcp, :request]` before it is dispatched, with
  `%{system_time: integer}` and the metadata `:account_id`, `:user_id`
  or `:service_account_id` (the other is nil), `:credential_id` (a service
  account's credential, or nil), `:client_id` (nil for an API key),
  `:method`, `:name` (the tool or resource URI, or nil), `:rpc_id`, and the
  OpenTelemetry
  `gen_ai.conversation.id` and `gen_ai.tool.call.id` an agent sent in
  `params._meta`, as `:conversation_id` and `:tool_call_id` (nil when
  absent or not a string). `GoodBaseWeb.DebugLog.MCPHandler` stores them.

  Browser session cookies are never accepted. Permissions are read from the
  database on every request, so a role change applies to the next call.

  An authorized request is handed to `Arbor.MCP.HttpPlug` with a
  `GoodBase.MCP.Context` as its application context. The user or service
  account is the request's principal and the account its tenant, so MCP
  sessions and stored tasks cannot be shared between them or between
  accounts.

  Runs after `GoodBaseWeb.MCP.LoadAccount`.
  """

  @behaviour Plug

  import Plug.Conn

  alias Arbor.MCP.HttpPlug
  alias Arbor.MCP.Server.AuthInfo
  alias GoodBase.Accounts.Scope
  alias GoodBase.Credentials
  alias GoodBase.MCP
  alias GoodBase.MCP.{Context, Policy}
  alias GoodBase.Oauth
  alias GoodBase.RateLimit
  alias GoodBaseWeb.BearerToken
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

  def call(conn, :account) do
    if MCP.enabled?(), do: call_mode(conn, :account), else: Error.not_found(conn)
  end

  defp call_mode(%Plug.Conn{method: "OPTIONS"} = conn, mode),
    do: conn |> assign(:mcp_mode, mode) |> dispatch(mode)

  defp call_mode(conn, mode),
    do: conn |> assign(:mcp_mode, mode) |> authorize_bearer(mode)

  @doc "Resolver `Arbor.MCP.HttpPlug` calls for the per-request context of tool handlers."
  @spec application_context(Plug.Conn.t()) :: Context.t() | nil
  def application_context(conn), do: conn.assigns[:mcp_scope]

  @doc """
  The request's principal: the user's id, or `"service:"` and the service
  account's id. Called by `Arbor.MCP.HttpPlug`.
  """
  @spec principal_id(Plug.Conn.t(), term(), term()) :: String.t() | nil
  def principal_id(conn, _request, _claims) do
    case conn.assigns[:mcp_scope] do
      %Context{scope: scope} -> principal(scope)
      nil -> nil
    end
  end

  @doc "The request's tenant: the account's id, or `\"admin\"` for `/admin/mcp`."
  @spec tenant_id(Plug.Conn.t(), term(), term()) :: String.t() | nil
  def tenant_id(conn, _request, _claims) do
    case conn.assigns[:mcp_scope] do
      %Context{scope: %{account: %{id: id}}} -> id
      %Context{} -> "admin"
      nil -> nil
    end
  end

  defp authorize_bearer(conn, mode) do
    case BearerToken.fetch(conn) do
      {:ok, value} -> authenticate(conn, mode, value)
      _ -> Error.unauthorized(conn, "invalid_request", "A bearer access token is required.")
    end
  end

  defp authenticate(conn, mode, value) do
    opts = [
      channel: :mcp,
      resource: resource_url(conn, mode),
      account: if(mode == :account, do: conn.assigns.mcp_account),
      allow_service_account: mode == :account,
      touch: false
    ]

    case Credentials.authenticate_bearer(value, opts) do
      {:ok, auth} -> authorize(conn, mode, auth, auth_info(value, auth, opts[:resource]))
      {:error, :unavailable} -> Error.unavailable(conn)
      {:error, _refused} -> invalid_token(conn)
    end
  end

  defp auth_info(value, auth, resource) do
    %AuthInfo{
      token: value,
      client_id: auth.credential.oauth_client_id,
      subject: principal(auth.scope),
      scopes: Policy.granted(Enum.join(auth.scopes, " ")),
      expires_at: auth.credential.expires_at && DateTime.to_unix(auth.credential.expires_at),
      audience: resource
    }
  end

  # Prefixed, so a service account never shares sessions or tasks with a user.
  defp principal(%Scope{service_account: %{id: id}}), do: "service:" <> id
  defp principal(%Scope{user: %{id: id}}), do: id

  defp invalid_token(conn),
    do: Error.unauthorized(conn, "invalid_token", "The access token is invalid or expired.")

  defp resource_url(conn, :account), do: Oauth.account_mcp_url(conn.assigns.mcp_account.slug)
  defp resource_url(_conn, :admin), do: Oauth.admin_mcp_url()

  defp authorize(conn, mode, auth, auth_info) do
    granted = auth_info.scopes
    rules = Policy.rules(mode)

    with {:ok, scope} <- connect(conn, mode, auth),
         :ok <- check_rate_limit(conn, scope),
         {:ok, body} <- request_body(conn),
         :ok <- authorize_scopes(conn, rules, body, granted),
         :ok <- authorize_methods(conn, rules, body),
         :ok <- authorize_permissions(conn, rules, body, scope),
         :ok <- touch(conn, auth) do
      emit_requests(body, scope, auth.credential)

      conn
      |> assign(:mcp_scope, %Context{scope: scope, oauth_scopes: granted})
      |> assign(:mcp_token_client_id, auth_info.client_id)
      |> HttpPlug.put_auth_info(auth_info)
      |> dispatch(mode)
    else
      {:halt, conn} -> conn
    end
  end

  defp connect(conn, mode, auth) do
    case connect_scope(conn, mode, auth) do
      {:ok, scope} -> {:ok, scope}
      {:error, :unauthorized} -> {:halt, Error.not_found(conn)}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:halt, Error.unavailable(conn)}
  end

  defp touch(conn, auth) do
    Credentials.touch(auth)
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:halt, Error.unavailable(conn)}
  end

  defp connect_scope(conn, :account, %{kind: :human_oauth, scope: %{user: user}}),
    do: MCP.connect_scope(user, conn.assigns.mcp_account)

  defp connect_scope(_conn, :admin, %{kind: :human_oauth, scope: %{user: user}}),
    do: MCP.connect_admin_scope(user)

  defp connect_scope(_conn, :account, %{kind: kind, scope: scope})
       when kind in [:service_api_key, :service_oauth] do
    if MCP.enabled_for?(scope), do: {:ok, scope}, else: {:error, :unauthorized}
  end

  defp check_rate_limit(conn, scope) do
    case RateLimit.check(:mcp, rate_limit_key(scope), rate_limit_opts(scope)) do
      {:allow, _count} -> :ok
      {:deny, retry_after_ms} -> {:halt, Error.too_many_requests(conn, retry_after_ms)}
    end
  end

  defp rate_limit_key(%Scope{account: nil, user: user}), do: "admin:#{user.id}"

  defp rate_limit_key(%Scope{account: account, service_account: %{id: id}}),
    do: "#{account.id}:sa:#{id}"

  defp rate_limit_key(%Scope{account: account, user: user}), do: "#{account.id}:#{user.id}"

  defp rate_limit_opts(%Scope{account: nil}), do: []
  defp rate_limit_opts(%Scope{account: account}), do: [account_id: account.id]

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
    case Policy.authorize_calls(rules, body, scope) do
      {:rpc_error, refusals} -> {:halt, Error.rpc_refused(conn, refusals)}
      :ok -> :ok
      {:error, refusals} -> {:halt, Error.permission_denied(conn, refusals)}
    end
  end

  defp emit_requests(body, scope, credential) do
    base = caller(scope, credential)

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

  defp caller(scope, credential) do
    %{
      account_id: scope.account && scope.account.id,
      user_id: scope.user && scope.user.id,
      service_account_id: scope.service_account && scope.service_account.id,
      credential_id: credential.id,
      client_id: credential.oauth_client_id
    }
  end

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: nil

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
