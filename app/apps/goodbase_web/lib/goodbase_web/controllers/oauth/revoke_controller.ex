defmodule GoodBaseWeb.Oauth.RevokeController do
  @moduledoc """
  OAuth token revocation endpoint.
  """

  @behaviour Boruta.Oauth.RevokeApplication

  use GoodBaseWeb, :controller

  alias Boruta.Oauth.Authorization.Client
  alias Boruta.Oauth.Error
  alias Boruta.Oauth.Request
  alias Boruta.Oauth.RevokeRequest
  alias GoodBase.Oauth
  alias GoodBase.Oauth.{ServiceTokens, TokenResource}

  alias GoodBaseWeb.Oauth.ErrorResponse

  plug GoodBaseWeb.Plugs.OauthParams, drop: ["grant_type"]

  plug GoodBaseWeb.Plugs.RateLimit,
       [bucket: :oauth_token, by: :ip, format: :oauth] when action in [:revoke]

  @doc "Revokes an access or refresh token."
  def revoke(%Plug.Conn{} = conn, params) do
    with {:ok, %RevokeRequest{} = request} <- Request.revoke_request(conn),
         {:ok, client_id} <- ServiceTokens.client_id(request.client_id) do
      revoke_as_service(conn, client_id, request)
    else
      _ -> revoke_as_other(conn, params)
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      revoke_error(conn, ErrorResponse.unavailable())
  end

  defp revoke_as_service(conn, client_id, request) do
    case ServiceTokens.revoke(client_id, request.client_authentication.value, request.token) do
      :ok ->
        revoke_success(conn)

      {:error, :invalid_client} ->
        revoke_error(conn, ErrorResponse.invalid_client())
    end
  end

  defp revoke_as_other(conn, params) do
    token_row = lookup_token_resource(params["token"])

    cond do
      # Only its own client may revoke it. The library checks no owner.
      ServiceTokens.service_token?(token_row) ->
        case authenticate(conn) do
          {:ok, _client} -> revoke_success(conn)
          {:error, error} -> revoke_error(conn, error)
        end

      token_row && token_row.resource == Oauth.api_url() && token_row.sub ->
        revoke_granted(conn, token_row, params["token"])

      true ->
        Boruta.Oauth.revoke(conn, __MODULE__)
    end
  end

  defp revoke_granted(conn, token_row, token) do
    kind = if token_row.value == token, do: :access, else: :refresh

    authenticate_client = fn ->
      case authenticate(conn) do
        {:ok, client} -> client.id
        {:error, error} -> GoodBase.Repo.rollback(error)
      end
    end

    case Oauth.GrantLifecycle.revoke(token_row, kind, authenticate_client) do
      {:ok, _} -> revoke_success(conn)
      {:error, error} -> revoke_error(conn, error)
    end
  end

  defp authenticate(conn) do
    with {:ok, request} <- Request.revoke_request(conn) do
      Client.authorize(
        id: request.client_id,
        source: request.client_authentication,
        grant_type: "revoke"
      )
    end
  end

  @doc "CORS preflight for revocation."
  def options(conn, _params) do
    send_resp(conn, 200, "")
  end

  @impl Boruta.Oauth.RevokeApplication
  def revoke_success(%Plug.Conn{} = conn) do
    send_resp(conn, 200, "")
  end

  @impl Boruta.Oauth.RevokeApplication
  def revoke_error(conn, %Error{} = error), do: ErrorResponse.render(conn, error)

  defp lookup_token_resource(token) when is_binary(token) and token != "" do
    TokenResource.get_by_value(token) || TokenResource.get_by_refresh_token(token)
  end

  defp lookup_token_resource(_), do: nil
end
