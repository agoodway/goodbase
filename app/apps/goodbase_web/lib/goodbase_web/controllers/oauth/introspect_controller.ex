defmodule GoodBaseWeb.Oauth.IntrospectController do
  @moduledoc """
  OAuth token introspection endpoint.
  """

  @behaviour Boruta.Oauth.IntrospectApplication

  use GoodBaseWeb, :controller

  alias Boruta.Oauth.Error
  alias Boruta.Oauth.IntrospectResponse
  alias GoodBase.Accounts
  alias GoodBase.Accounts.User
  alias GoodBase.Oauth
  alias GoodBase.Oauth.TokenResource

  plug GoodBaseWeb.Plugs.RateLimit,
       [bucket: :oauth_token, by: :ip, format: :oauth] when action in [:introspect]

  @doc "Introspects an access or refresh token."
  def introspect(%Plug.Conn{} = conn, _params) do
    conn |> Boruta.Oauth.introspect(__MODULE__)
  end

  @impl Boruta.Oauth.IntrospectApplication
  def introspect_success(conn, %IntrospectResponse{active: false}) do
    json(conn, %{"active" => false})
  end

  def introspect_success(conn, %IntrospectResponse{} = response) do
    case {Accounts.get_user(response.sub), bound_resource(conn)} do
      {%User{} = user, resource} when is_binary(resource) ->
        json(conn, %{
          "active" => true,
          "client_id" => response.client_id,
          "username" => user.email,
          "scope" => response.scope,
          "sub" => response.sub,
          "iss" => response.iss || Oauth.issuer(),
          "exp" => response.exp,
          "iat" => response.iat,
          "aud" => resource
        })

      _ ->
        json(conn, %{"active" => false})
    end
  end

  defp bound_resource(conn) do
    token = Oauth.request_param(conn, "token")

    case TokenResource.get_by_value(token) || TokenResource.get_by_refresh_token(token) do
      %{resource: resource} when is_binary(resource) and resource != "" -> resource
      _ -> nil
    end
  end

  @impl Boruta.Oauth.IntrospectApplication
  def introspect_error(conn, %Error{status: status, error: error, error_description: description}) do
    conn
    |> put_status(status)
    |> json(%{"error" => error, "error_description" => description})
  end
end
