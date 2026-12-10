defmodule GoodBaseWeb.Oauth.TokenController do
  @moduledoc """
  OAuth token endpoint (authorization-code + PKCE and refresh).
  """

  @behaviour Boruta.Oauth.TokenApplication

  use GoodBaseWeb, :controller

  alias Boruta.Oauth.Error
  alias Boruta.Oauth.TokenResponse
  alias GoodBase.Accounts
  alias GoodBase.Accounts.User
  alias GoodBase.Oauth
  alias GoodBase.Oauth.TokenResource
  alias GoodBase.Repo

  plug GoodBaseWeb.Plugs.RateLimit,
       [bucket: :oauth_token, by: :ip, format: :oauth] when action in [:token]

  @doc "Exchanges an authorization code or refresh token."
  def token(%Plug.Conn{} = conn, _params) do
    conn =
      conn
      |> Oauth.bind_resource()
      |> Oauth.bind_stored_client()
      |> Oauth.canonicalize_redirect_uri()

    resource = Oauth.request_param(conn, "resource")

    cond do
      conn.assigns[:oauth_invalid_client] ->
        token_error(conn, %Error{
          status: :unauthorized,
          error: :invalid_client,
          error_description: "client_id is invalid"
        })

      conn.assigns[:oauth_invalid_target] ->
        invalid_target(conn)

      bound_resource?(conn, resource) ->
        exchange_token(conn)

      true ->
        invalid_target(conn)
    end
  end

  defp invalid_target(conn) do
    token_error(conn, %Error{
      status: :bad_request,
      error: :invalid_target,
      error_description: "resource does not match this authorization server"
    })
  end

  defp exchange_token(conn) do
    if Oauth.request_param(conn, "grant_type") == "refresh_token" do
      rotate_refresh(conn)
    else
      Boruta.Oauth.token(conn, __MODULE__)
    end
  end

  defp rotate_refresh(conn) do
    case Repo.transaction(fn -> token_inside_transaction(conn) end) do
      {:ok, result_conn} -> result_conn
      {:error, result_conn} -> result_conn
    end
  end

  defp token_inside_transaction(conn) do
    case TokenResource.claim_unrevoked_refresh(Oauth.request_param(conn, "refresh_token")) do
      :ok -> exchange_claimed_refresh(conn)
      :error -> Repo.rollback(invalid_refresh(conn))
    end
  end

  defp exchange_claimed_refresh(conn) do
    result_conn = Boruta.Oauth.token(conn, __MODULE__)

    if is_integer(result_conn.status) and result_conn.status >= 400 do
      Repo.rollback(result_conn)
    else
      result_conn
    end
  end

  defp invalid_refresh(conn) do
    token_error(conn, %Error{
      status: :bad_request,
      error: :invalid_grant,
      error_description: "refresh token is invalid, expired, or revoked"
    })
  end

  @doc "CORS preflight for the token endpoint."
  def options(conn, _params) do
    send_resp(conn, 200, "")
  end

  @impl Boruta.Oauth.TokenApplication
  def token_success(conn, %TokenResponse{} = response) do
    resource = Oauth.request_param(conn, "resource")

    with :ok <- TokenResource.stamp_value(response.access_token, resource),
         :ok <- require_complete_owner(response, resource) do
      render_token(conn, response)
    else
      :incomplete ->
        reject_issued_token(conn, response, :invalid_grant, "resource owner no longer exists")

      :unauthorized ->
        reject_issued_token(
          conn,
          response,
          :invalid_grant,
          "resource owner is no longer authorized for this resource"
        )

      :error ->
        reject_issued_token(
          conn,
          response,
          :invalid_target,
          "resource does not match this authorization server"
        )
    end
  end

  @impl Boruta.Oauth.TokenApplication
  def token_error(conn, %Error{status: status, error: error, error_description: description}) do
    conn
    |> put_status(status)
    |> json(%{"error" => error, "error_description" => description})
  end

  defp bound_resource?(conn, resource) do
    Oauth.valid_resource?(resource) and stored_resource_matches?(conn, resource)
  end

  defp stored_resource_matches?(conn, resource) do
    case Oauth.request_param(conn, "grant_type") do
      "authorization_code" ->
        TokenResource.matches_value?(Oauth.request_param(conn, "code"), resource)

      "refresh_token" ->
        TokenResource.matches_refresh?(Oauth.request_param(conn, "refresh_token"), resource)

      _ ->
        false
    end
  end

  defp require_complete_owner(%TokenResponse{token: %{sub: sub}}, resource) do
    case Accounts.get_user(sub) do
      %User{} = user ->
        if resource == Oauth.admin_mcp_url() and not user.superadmin,
          do: :unauthorized,
          else: :ok

      nil ->
        :incomplete
    end
  end

  defp require_complete_owner(_, _resource), do: :incomplete

  defp reject_issued_token(conn, response, error, description) do
    TokenResource.delete_by_value(response.access_token)

    token_error(conn, %Error{
      status: :bad_request,
      error: error,
      error_description: description
    })
  end

  defp render_token(conn, response) do
    body =
      %{
        "token_type" => response.token_type,
        "access_token" => response.access_token,
        "expires_in" => response.expires_in,
        "refresh_token" => response.refresh_token,
        "id_token" => response.id_token,
        "scope" => token_scope(response)
      }
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()

    conn
    |> put_resp_header("pragma", "no-cache")
    |> put_resp_header("cache-control", "no-store")
    |> json(body)
  end

  defp token_scope(%{token: %{scope: scope}}) when is_binary(scope) and scope != "", do: scope
  defp token_scope(_), do: nil
end
