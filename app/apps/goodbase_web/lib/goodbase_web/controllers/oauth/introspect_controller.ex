defmodule GoodBaseWeb.Oauth.IntrospectController do
  @moduledoc """
  OAuth token introspection endpoint.
  """

  @behaviour Boruta.Oauth.IntrospectApplication

  use GoodBaseWeb, :controller

  alias Boruta.Oauth.Authorization.AccessToken
  alias Boruta.Oauth.Error
  alias Boruta.Oauth.IntrospectResponse
  alias GoodBase.Accounts
  alias GoodBase.Accounts.User
  alias GoodBase.{Credentials, MCP, Oauth}
  alias GoodBase.Oauth.{ServiceTokens, TokenResource}

  alias GoodBaseWeb.Oauth.ErrorResponse

  plug GoodBaseWeb.Plugs.OauthParams, drop: ["grant_type"]

  plug GoodBaseWeb.Plugs.RateLimit,
       [bucket: :oauth_token, by: :ip, format: :oauth] when action in [:introspect]

  @doc "Introspects an access or refresh token."
  def introspect(%Plug.Conn{} = conn, _params) do
    Boruta.Oauth.introspect(conn, __MODULE__)
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      introspect_error(conn, ErrorResponse.unavailable())
  end

  @impl Boruta.Oauth.IntrospectApplication
  def introspect_success(conn, %IntrospectResponse{active: false}) do
    # Boruta has already authenticated the introspector and checked access.
    raw = Oauth.request_param(conn, "token")

    with %TokenResource{resource: resource, sub: sub} when is_binary(sub) <-
           TokenResource.get_by_refresh_token(raw),
         true <- resource == Oauth.api_url(),
         {:ok, token} <- AccessToken.authorize(refresh_token: raw) do
      introspect_success(conn, IntrospectResponse.from_token(token))
    else
      _ -> json(conn, %{"active" => false})
    end
  end

  def introspect_success(conn, %IntrospectResponse{sub: nil} = response) do
    row = TokenResource.get_by_value(Oauth.request_param(conn, "token"))

    if ServiceTokens.service_token?(row),
      do: introspect_service(conn, row, response),
      else: introspect_machine(conn, response)
  end

  def introspect_success(conn, %IntrospectResponse{} = response) do
    resource = bound_resource(conn)

    checked =
      if resource == Oauth.api_url(),
        do: Oauth.GrantLifecycle.introspect(Oauth.request_param(conn, "token"), response),
        else: response

    case {Accounts.get_user(response.sub), checked} do
      {%User{} = user, %IntrospectResponse{} = response} when is_binary(resource) ->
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

  # The library answers from its cache. Ask what the token may do right now.
  defp introspect_service(conn, row, response) do
    channel = if row.resource == Oauth.api_url(), do: :api, else: :mcp

    opts = [
      channel: channel,
      resource: row.resource,
      allow_human_oauth: false,
      touch: false
    ]

    with {:ok, %{kind: :service_oauth, scope: scope} = auth} <-
           Credentials.authenticate_bearer(row.value, opts),
         true <- channel == :api or MCP.enabled_for?(scope) do
      json(conn, %{
        "active" => true,
        "client_id" => row.client_id,
        "scope" => Enum.join(auth.scopes, " "),
        "iss" => response.iss || Oauth.issuer(),
        "exp" => row.expires_at,
        "iat" => response.iat,
        "aud" => row.resource,
        "account_id" => scope.account.id,
        "service_account_id" => scope.service_account.id,
        "principal_kind" => "service_account"
      })
    else
      {:error, :unavailable} ->
        introspect_error(conn, ErrorResponse.unavailable())

      _ ->
        json(conn, %{"active" => false})
    end
  end

  defp introspect_machine(conn, response) do
    resource = bound_resource(conn)

    if Oauth.Provisioning.machine_grant?(response.client_id, resource, response.scope) do
      json(conn, %{
        "active" => true,
        "client_id" => response.client_id,
        "scope" => response.scope,
        "iss" => response.iss || Oauth.issuer(),
        "exp" => response.exp,
        "iat" => response.iat,
        "aud" => resource
      })
    else
      json(conn, %{"active" => false})
    end
  end

  defp bound_resource(conn) do
    token = Oauth.request_param(conn, "token")

    case TokenResource.get_by_value(token) || TokenResource.get_by_refresh_token(token) do
      %{resource: resource} when is_binary(resource) and resource != "" ->
        resource

      _ ->
        nil
    end
  end

  @impl Boruta.Oauth.IntrospectApplication
  def introspect_error(conn, %Error{} = error), do: ErrorResponse.render(conn, error)
end
