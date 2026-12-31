defmodule GoodBaseWeb.Oauth.RevokeController do
  @moduledoc """
  OAuth token revocation endpoint.
  """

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
  def revoke(%Plug.Conn{} = conn, _params) do
    with {:ok, %RevokeRequest{} = request} <- Request.revoke_request(conn),
         :ok <- revoke_token(request) do
      send_resp(conn, 200, "")
    else
      {:error, :invalid_client} -> revoke_error(conn, ErrorResponse.invalid_client())
      {:error, error} -> revoke_error(conn, error)
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      revoke_error(conn, ErrorResponse.unavailable())
  end

  defp revoke_token(request) do
    case ServiceTokens.client_id(request.client_id) do
      {:ok, client_id} ->
        ServiceTokens.revoke(client_id, request.client_authentication.value, request.token)

      :error ->
        revoke_as_other(lookup_token_resource(request.token), request)
    end
  end

  defp revoke_as_other(row, request) do
    if row && row.resource == Oauth.api_url() && row.sub do
      revoke_granted(row, request)
    else
      with {:ok, client} <- authenticate(request), do: revoke_single(row, client.id)
    end
  end

  defp revoke_single(%TokenResource{type: "access_token", value: value}, client_id) do
    rows = TokenResource.revoke_value(value, client_id)
    GoodBase.Repo.after_commit(fn -> TokenResource.invalidate_rows(rows) end)
  end

  defp revoke_single(_, _), do: :ok

  defp revoke_granted(token_row, request) do
    kind = if token_row.value == request.token, do: :access, else: :refresh

    authenticate_client = fn ->
      case authenticate(request) do
        {:ok, client} -> client.id
        {:error, error} -> GoodBase.Repo.rollback(error)
      end
    end

    with {:ok, _} <- Oauth.GrantLifecycle.revoke(token_row, kind, authenticate_client), do: :ok
  end

  defp authenticate(request) do
    Client.authorize(
      id: request.client_id,
      source: request.client_authentication,
      grant_type: "revoke"
    )
  end

  @doc "CORS preflight for revocation."
  def options(conn, _params) do
    send_resp(conn, 200, "")
  end

  defp revoke_error(conn, %Error{} = error), do: ErrorResponse.render(conn, error)

  defp lookup_token_resource(token) when is_binary(token) and token != "" do
    TokenResource.get_by_value(token) || TokenResource.get_by_refresh_token(token)
  end

  defp lookup_token_resource(_), do: nil
end
