defmodule GoodBaseWeb.Oauth.TokenController do
  @moduledoc """
  OAuth token endpoint: authorization code with PKCE, refresh, and client
  credentials for service accounts and for clients in the deployment's config.
  """

  @behaviour Boruta.Oauth.TokenApplication

  use GoodBaseWeb, :controller

  alias Boruta.Oauth.Authorization.Client
  alias Boruta.Oauth.Error
  alias Boruta.Oauth.Request
  alias Boruta.Oauth.Token
  alias Boruta.Oauth.TokenResponse
  alias GoodBase.AccountContext
  alias GoodBase.Accounts
  alias GoodBase.Accounts.User
  alias GoodBase.Authorization
  alias GoodBase.Oauth
  alias GoodBase.Oauth.{ServiceTokens, TokenResource}
  alias GoodBase.Repo
  alias GoodBase.ServiceAccounts.Credential
  alias GoodBaseWeb.ClientIP
  alias GoodBaseWeb.Oauth.ErrorResponse
  alias GoodBaseWeb.Plugs.RateLimit

  plug GoodBaseWeb.Plugs.OauthParams

  plug GoodBaseWeb.Plugs.RateLimit,
       [bucket: :oauth_token, by: :ip, format: :oauth] when action in [:token]

  @doc "Exchanges an authorization code, a refresh token or client credentials."
  def token(%Plug.Conn{} = conn, _params) do
    if Oauth.request_param(conn, "grant_type") == "client_credentials",
      do: client_credentials(conn),
      else: exchange(conn)
  end

  defp client_credentials(conn) do
    with {:ok, request} <- Request.token_request(conn) do
      case ServiceTokens.client_id(request.client_id) do
        {:ok, id} -> service_token(conn, id, request.client_authentication.value)
        :error -> exchange(conn)
      end
    else
      {:error, %Error{} = error} -> token_error(conn, error)
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      token_error(conn, ErrorResponse.unavailable())
  end

  # Until the secret is verified, attempts count per address: a client id is
  # not secret, so counting them for the client would let anyone block it.
  defp service_token(conn, client_id, secret) do
    with %{halted: false} = conn <- limit(conn, client_id <> ":" <> ClientIP.from_conn(conn)),
         {:ok, credential} <- ServiceTokens.authenticate(client_id, secret),
         %{halted: false} = conn <- limit(conn, client_id) do
      issue_service_token(Oauth.bind_resource(conn), credential)
    else
      {:error, :invalid_client} -> token_error(conn, ErrorResponse.invalid_client())
      denied -> denied
    end
  end

  defp limit(conn, id) do
    opts = [bucket: :oauth_token_client, by: fn _conn -> "client:" <> id end, format: :oauth]
    RateLimit.call(conn, RateLimit.init(opts))
  end

  defp issue_service_token(%{assigns: %{oauth_invalid_target: true}} = conn, _credential),
    do: invalid_target(conn)

  defp issue_service_token(conn, %Credential{} = credential) do
    resource = Oauth.request_param(conn, "resource")

    case ServiceTokens.issue(credential, resource, Oauth.request_param(conn, "scope")) do
      {:ok, issued} ->
        render_token(conn, %{
          token_type: "bearer",
          access_token: issued.access_token,
          expires_in: issued.expires_in,
          refresh_token: nil,
          id_token: nil,
          token: %{scope: issued.scope}
        })

      {:error, :invalid_client} ->
        token_error(conn, ErrorResponse.invalid_client())

      {:error, :invalid_target} ->
        invalid_target(conn)

      {:error, :invalid_scope} ->
        token_error(conn, %Error{
          status: :bad_request,
          error: :invalid_scope,
          error_description: "scope must name scopes this client holds for the resource"
        })
    end
  end

  defp exchange(conn) do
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

      Oauth.request_param(conn, "grant_type") == "client_credentials" and
          Oauth.Provisioning.confidential_clients() != [] ->
        issue_token(conn)

      blank_refresh_scope?(conn) ->
        token_error(conn, %Error{
          status: :bad_request,
          error: :invalid_scope,
          error_description: "scope must not be blank"
        })

      true ->
        with {:ok, target} <- Oauth.fetch_resource(resource),
             %TokenResource{} <- stored_credential(conn, resource) do
          exchange_token(conn, target, resource)
        else
          _ -> invalid_target(conn)
        end
    end
  end

  defp blank_refresh_scope?(conn) do
    if refresh?(conn) do
      case Oauth.request_param(conn, "scope") do
        scope when is_binary(scope) -> String.trim(scope) == ""
        _ -> false
      end
    else
      false
    end
  end

  defp invalid_target(conn) do
    token_error(conn, %Error{
      status: :bad_request,
      error: :invalid_target,
      error_description: "resource does not match this authorization server"
    })
  end

  defp exchange_token(conn, :api, resource) do
    row = stored_credential(conn, resource)
    kind = if refresh?(conn), do: :refresh, else: :code
    issue = fn -> Boruta.Oauth.token(assign(conn, :api_exchange, true), __MODULE__) end

    case Oauth.GrantLifecycle.exchange(
           row,
           kind,
           Oauth.request_param(conn, "scope"),
           issue,
           &verified_replay?(conn, &1)
         ) do
      {:ok, :replay} ->
        invalid_grant(conn, "invalid or expired credential")

      {:ok, response} ->
        render_token(conn, response)

      {:error, %Error{} = error} ->
        token_error(conn, error)

      {:error, :invalid_scope} ->
        token_error(conn, %Error{
          status: :bad_request,
          error: :invalid_scope,
          error_description: "invalid refresh scope"
        })

      _ ->
        invalid_grant(conn, "invalid or expired credential")
    end
  end

  defp exchange_token(conn, key, resource) when is_atom(key) and key != :admin do
    exchange_transaction(fn ->
      with %TokenResource{sub: sub} <- stored_credential(conn, resource),
           %User{confirmed_at: confirmed_at} when not is_nil(confirmed_at) <-
             Accounts.get_user(sub) do
        issue_token(conn)
      else
        _ -> invalid_grant(conn, "resource owner is no longer authorized for this resource")
      end
    end)
  end

  defp exchange_token(conn, {:account, account}, resource) do
    exchange_transaction(fn ->
      with :ok <- Authorization.lock_account_for_access(account),
           %TokenResource{sub: sub} <- stored_credential(conn, resource),
           %User{} = user <- Accounts.get_user(sub),
           true <- AccountContext.user_has_access?(user, account) do
        issue_token(conn)
      else
        _ -> invalid_grant(conn, "resource owner is no longer authorized for this resource")
      end
    end)
  end

  defp exchange_token(conn, :admin, _resource) do
    if refresh?(conn),
      do: exchange_transaction(fn -> issue_token(conn) end),
      else: issue_token(conn)
  end

  defp verified_replay?(conn, code) do
    with {:ok, %Boruta.Oauth.AuthorizationCodeRequest{} = request} <-
           Request.token_request(conn),
         true <- request.code == code.value and request.redirect_uri == code.redirect_uri,
         true <- is_binary(request.code_verifier) and code.code_challenge_method == "S256",
         {:ok, client} <-
           Client.authorize(
             id: request.client_id,
             source: request.client_authentication,
             redirect_uri: request.redirect_uri,
             grant_type: request.grant_type,
             code_verifier: request.code_verifier
           ) do
      challenge =
        :crypto.hash(:sha256, request.code_verifier) |> Base.url_encode64(padding: false)

      client.id == code.client_id and
        Token.hash(challenge) == code.code_challenge_hash
    else
      _ -> false
    end
  end

  defp exchange_transaction(fun) do
    case Repo.transaction(fun) do
      {:ok, result_conn} -> result_conn
      {:error, result_conn} -> result_conn
    end
  end

  defp issue_token(conn) do
    if refresh?(conn) do
      case TokenResource.claim_unrevoked_refresh(Oauth.request_param(conn, "refresh_token")) do
        :ok ->
          exchange_claimed_refresh(conn)

        :error ->
          Repo.rollback(invalid_grant(conn, "refresh token is invalid, expired, or revoked"))
      end
    else
      Boruta.Oauth.token(conn, __MODULE__)
    end
  end

  defp refresh?(conn), do: Oauth.request_param(conn, "grant_type") == "refresh_token"

  defp exchange_claimed_refresh(conn) do
    result_conn = Boruta.Oauth.token(conn, __MODULE__)

    if is_integer(result_conn.status) and result_conn.status >= 400 do
      Repo.rollback(result_conn)
    else
      result_conn
    end
  end

  defp invalid_grant(conn, description) do
    token_error(conn, %Error{
      status: :bad_request,
      error: :invalid_grant,
      error_description: description
    })
  end

  @doc "CORS preflight for the token endpoint."
  def options(conn, _params) do
    send_resp(conn, 200, "")
  end

  @impl Boruta.Oauth.TokenApplication
  def token_success(%{assigns: %{api_exchange: true}}, response), do: response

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
  def token_error(%{assigns: %{api_exchange: true}}, error), do: Repo.rollback(error)

  def token_error(conn, %Error{} = error), do: ErrorResponse.render(conn, error)

  defp stored_credential(conn, resource) do
    credential =
      case Oauth.request_param(conn, "grant_type") do
        "authorization_code" ->
          TokenResource.get_by_value(Oauth.request_param(conn, "code"))

        "refresh_token" ->
          TokenResource.get_by_refresh_token(Oauth.request_param(conn, "refresh_token"))

        _ ->
          nil
      end

    case credential do
      %TokenResource{resource: ^resource} -> credential
      _ -> nil
    end
  end

  defp require_complete_owner(
         %TokenResponse{token: %{sub: nil, client: %{id: id}, scope: scope}},
         resource
       ) do
    if Oauth.Provisioning.machine_grant?(id, resource, scope), do: :ok, else: :unauthorized
  end

  defp require_complete_owner(%TokenResponse{token: %{sub: sub}}, resource) do
    case Accounts.get_user(sub) do
      %User{} = user ->
        cond do
          resource == Oauth.admin_mcp_url() and not user.superadmin -> :unauthorized
          resource == Oauth.api_url() and is_nil(user.confirmed_at) -> :unauthorized
          true -> :ok
        end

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
