defmodule GoodBaseWeb.MCP.Error do
  @moduledoc "Error responses of the MCP endpoint."

  import Plug.Conn

  alias GoodBase.MCP.Policy
  alias GoodBase.Oauth
  alias GoodBase.RateLimit

  # JSON-RPC error code for a call the member's roles do not allow.
  @permission_denied -32_003
  @not_run "Not run: another call in this batch was refused"

  @doc "HTTP 401 JSON body with an account-specific WWW-Authenticate challenge."
  @spec unauthorized(Plug.Conn.t(), String.t(), String.t()) :: Plug.Conn.t()
  def unauthorized(conn, error, description) do
    send_auth_error(conn, 401, error, description, [])
  end

  @doc "HTTP 403 JSON body with an account-specific WWW-Authenticate challenge."
  @spec forbidden(Plug.Conn.t(), String.t(), String.t(), keyword()) :: Plug.Conn.t()
  def forbidden(conn, error, description, opts \\ []) do
    send_auth_error(conn, 403, error, description, opts)
  end

  @doc "HTTP 429 JSON body with Retry-After and CORS headers."
  @spec too_many_requests(Plug.Conn.t(), non_neg_integer()) :: Plug.Conn.t()
  def too_many_requests(conn, retry_after_ms) do
    seconds = RateLimit.retry_after_seconds(retry_after_ms)

    conn
    |> put_resp_header("retry-after", Integer.to_string(seconds))
    |> send_json(429, %{
      error: "rate_limited",
      error_description: "Too many requests. Please try again later."
    })
  end

  @doc """
  HTTP 503 for a token that could not be checked. It may be valid, so this is
  not an OAuth challenge.
  """
  @spec unavailable(Plug.Conn.t()) :: Plug.Conn.t()
  def unavailable(conn) do
    send_json(conn, 503, %{
      error: "temporarily_unavailable",
      error_description: "Authorization is unavailable. Please try again later."
    })
  end

  @doc "Generic JSON HTTP 404 that does not disclose account data."
  @spec not_found(Plug.Conn.t()) :: Plug.Conn.t()
  def not_found(conn) do
    send_json(conn, 404, %{error: "not_found", error_description: "Not found"})
  end

  @doc """
  HTTP 415 for a POST whose body was not parsed as JSON. The endpoint only
  checks, and only hands to the MCP server, a body `Plug.Parsers` decoded.
  """
  @spec unsupported_media_type(Plug.Conn.t()) :: Plug.Conn.t()
  def unsupported_media_type(conn) do
    send_json(conn, 415, %{
      error: "unsupported_media_type",
      error_description: "MCP requests must be sent as application/json."
    })
  end

  @doc "HTTP 403 insufficient_scope advertising `required` scopes."
  @spec insufficient_scope(Plug.Conn.t(), [String.t()] | String.t()) :: Plug.Conn.t()
  def insufficient_scope(conn, required) do
    scopes = List.wrap(required)
    scopes = if scopes == [], do: Policy.scopes(), else: scopes
    scope = Enum.join(scopes, " ")

    forbidden(
      conn,
      "insufficient_scope",
      "The access token is missing the #{scope} scope.",
      scope: scope
    )
  end

  @doc """
  Refuses the request's tool calls the member's roles do not allow, as
  JSON-RPC errors (code `-32003`) over HTTP 200: signing in again would not
  help, so this is not an OAuth challenge. Shaped as `rpc_refused/2`.
  """
  @spec permission_denied(Plug.Conn.t(), [Policy.refusal()]) :: Plug.Conn.t()
  def permission_denied(conn, [_ | _] = refusals) do
    rpc_refused(
      conn,
      for %{id: id, permission: permission} <- refusals do
        message =
          if is_binary(permission),
            do: "Missing permission: #{permission}",
            else: "Superadmin access required"

        %{id: id, code: @permission_denied, message: message}
      end
    )
  end

  @doc """
  Refuses a request as JSON-RPC errors over HTTP 200, before any of it runs.

  A single request gets its one error. A batch is refused whole: one error
  per member that has an `id`, its own for a refused member, and "Not run"
  with the first refusal's code for the others. A batch of notifications
  only gets HTTP 202 with no body.
  """
  @spec rpc_refused(Plug.Conn.t(), [Policy.rpc_refusal()]) :: Plug.Conn.t()
  def rpc_refused(conn, [first | _] = refusals) do
    case Policy.unwrap(conn.body_params) do
      {:batch, members} ->
        errors = for %{"id" => id} <- members, do: batch_error(id, refusals, first.code)
        send_batch_errors(conn, errors)

      {:single, _request} ->
        send_json(conn, 200, rpc_error(first))
    end
  end

  defp send_batch_errors(conn, []), do: conn |> put_cors_origin() |> send_resp(202, "") |> halt()
  defp send_batch_errors(conn, errors), do: send_json(conn, 200, errors)

  defp batch_error(id, refusals, code) do
    case Enum.find(refusals, &(&1.id == id)) do
      nil -> rpc_error(%{id: id, code: code, message: @not_run})
      refusal -> rpc_error(refusal)
    end
  end

  defp rpc_error(%{id: id, code: code, message: message}) do
    %{jsonrpc: "2.0", id: id, error: %{code: code, message: message}}
  end

  @doc "Echo an allowed request Origin on MCP error responses."
  @spec put_cors_origin(Plug.Conn.t()) :: Plug.Conn.t()
  def put_cors_origin(conn) do
    case List.first(get_req_header(conn, "origin")) do
      origin when is_binary(origin) ->
        if allowed_origin?(origin) do
          put_resp_header(conn, "access-control-allow-origin", origin)
        else
          conn
        end

      _missing ->
        conn
    end
  end

  defp allowed_origin?(origin) do
    allowed =
      :goodbase
      |> Application.get_env(GoodBase.MCP, [])
      |> Keyword.get(:allowed_origins, [])

    allowed == :any or origin in allowed
  end

  defp send_json(conn, status, body) do
    conn
    |> put_cors_origin()
    |> put_resp_header("vary", "Origin")
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end

  defp send_auth_error(conn, status, error, description, opts) do
    conn
    |> put_resp_header("www-authenticate", www_authenticate(conn, error, description, opts))
    |> send_json(status, %{error: error, error_description: description})
  end

  defp www_authenticate(conn, error, description, opts) do
    metadata =
      case conn.assigns[:mcp_mode] do
        :admin -> Oauth.admin_protected_resource_metadata_url()
        _ -> Oauth.protected_resource_metadata_url(conn.assigns.mcp_account.slug)
      end

    [
      ~s(Bearer realm="goodbase"),
      ~s(error="#{error}"),
      ~s(error_description="#{description}"),
      ~s(resource_metadata="#{metadata}")
    ]
    |> maybe_scope_param(opts[:scope])
    |> Enum.join(", ")
  end

  defp maybe_scope_param(parts, scope) when is_binary(scope) and scope != "" do
    parts ++ [~s(scope="#{scope}")]
  end

  defp maybe_scope_param(parts, scopes) when is_list(scopes) and scopes != [] do
    maybe_scope_param(parts, Enum.join(scopes, " "))
  end

  defp maybe_scope_param(parts, _), do: parts
end
