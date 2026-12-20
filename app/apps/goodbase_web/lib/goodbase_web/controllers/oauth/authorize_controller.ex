defmodule GoodBaseWeb.Oauth.AuthorizeController do
  @moduledoc """
  Authorization-code + PKCE authorize endpoint. Requires login, then consent.
  """

  @behaviour Boruta.Oauth.AuthorizeApplication

  use GoodBaseWeb, :controller

  alias Boruta.Oauth.AuthorizeResponse
  alias Boruta.Oauth.Error
  alias GoodBase.Authorization
  alias GoodBase.Oauth
  alias GoodBase.Oauth.Consent
  alias GoodBase.Oauth.ResourceOwners
  alias GoodBase.Oauth.TokenResource
  alias GoodBase.Repo

  @doc "Starts the authorization-code + PKCE flow."
  def authorize(%Plug.Conn{} = conn, _params) do
    conn
    |> Oauth.bind_resource()
    |> Oauth.bind_resolved_client()
    |> Oauth.canonicalize_redirect_uri()
    |> Oauth.canonicalize_scope()
    |> authorize_logged_in(conn.assigns.current_scope.user)
  end

  defp authorize_logged_in(conn, user) do
    cond do
      conn.assigns[:oauth_invalid_scope] ->
        invalid_scope(conn)

      missing_client_id?(conn) ->
        invalid_request(conn, "client_id is required")

      conn.assigns[:oauth_invalid_client] ->
        invalid_client(conn)

      conn.assigns[:oauth_invalid_target] ->
        invalid_target(conn)

      true ->
        authorize_logged_in_params(conn, user)
    end
  end

  defp missing_client_id?(conn) do
    id = Oauth.request_param(conn, "client_id")
    not is_binary(id) or id == ""
  end

  defp authorize_logged_in_params(conn, user) do
    cond do
      conn.query_params["response_type"] != "code" ->
        invalid_request(conn, "response_type must be code")

      conn.query_params["code_challenge_method"] != "S256" ->
        invalid_request(conn, "code_challenge_method must be S256")

      not matching_redirect?(conn) ->
        invalid_request(conn, "redirect_uri does not match the registered client")

      true ->
        authorize_resource(conn, user)
    end
  end

  defp authorize_resource(conn, user) do
    case Oauth.fetch_resource(conn.query_params["resource"]) do
      {:ok, :api} ->
        authorize_api(conn, user)

      {:ok, key} when is_atom(key) and key != :admin ->
        authorize_access(conn, user, key, api_user_scope(user))

      {:ok, {:account, account}} ->
        authorize_account(conn, user, account)

      {:ok, :admin} ->
        authorize_access(conn, user, :admin, GoodBase.MCP.connect_admin_scope(user))

      :error ->
        invalid_target(conn)
    end
  end

  defp authorize_api(conn, user) do
    client = conn.assigns.oauth_client

    result = Repo.transaction(fn -> decide_api(conn, user, client) end)

    case result do
      {:ok, {:issued, response}} -> finish_authorization(conn, response)
      {:ok, {:prompt, pending}} -> consent_redirect(pending)
      {:ok, result_conn} -> result_conn
      {:error, :invalid_grant} -> invalid_target(conn)
      {:error, _} -> invalid_request(conn, "restart authorization")
    end
  end

  defp decide_api(conn, user, client) do
    fresh = Oauth.GrantLifecycle.lock_owner(user.id)
    revision = Oauth.GrantLifecycle.lock_revision(user.id, client.id)

    conn =
      conn
      |> assign(:oauth_revision, revision)
      |> assign(:oauth_client, Repo.get(Boruta.Ecto.Client, client.id))

    cond do
      not matching_redirect?(conn) ->
        Repo.rollback(:invalid_client)

      conn.query_params["consent_ok"] && not valid_decision?(conn, revision) ->
        Repo.rollback(:stale)

      true ->
        authorize_access(conn, fresh, :api, api_user_scope(fresh))
    end
  end

  defp valid_decision?(conn, revision) do
    just_allowed?(conn) and get_session(conn, :oauth_revision) == revision
  end

  defp api_user_scope(%{confirmed_at: confirmed_at} = user) when not is_nil(confirmed_at),
    do: {:ok, user}

  defp api_user_scope(_user), do: {:error, :unauthorized}

  defp authorize_account(conn, user, account) do
    {:ok, result} =
      Repo.transaction(fn ->
        case Authorization.lock_account_for_access(account) do
          :ok ->
            authorize_access(
              conn,
              user,
              {:account, account},
              GoodBase.MCP.connect_scope(user, account)
            )

          {:error, :unauthorized} ->
            invalid_target(conn)
        end
      end)

    result
  end

  defp authorize_access(conn, user, target, scope_result) do
    resource_owner = ResourceOwners.to_resource_owner(user)

    cond do
      not match?({:ok, _}, scope_result) ->
        invalid_target(conn)

      requested_scopes(conn, target) == [] ->
        invalid_scope(conn)

      remembered_grant?(conn, user, target) ->
        Boruta.Oauth.authorize(conn, resource_owner, __MODULE__)

      true ->
        Boruta.Oauth.preauthorize(conn, resource_owner, __MODULE__)
    end
  end

  @impl Boruta.Oauth.AuthorizeApplication
  def authorize_success(conn, %AuthorizeResponse{} = response) do
    resource = conn.query_params["resource"]

    if resource == Oauth.api_url() do
      Oauth.GrantLifecycle.issue_code(
        conn.assigns.current_scope.user.id,
        conn.assigns.oauth_client.id,
        requested_scopes(conn, :api),
        response.code
      )

      {:issued, response}
    else
      case TokenResource.stamp_value(response.code, resource) do
        :ok ->
          finish_authorization(conn, response)

        :error ->
          TokenResource.delete_by_value(response.code)
          invalid_request(conn, "failed to bind authorization code to resource")
      end
    end
  end

  defp finish_authorization(conn, response) do
    url =
      response
      |> AuthorizeResponse.redirect_to_url()
      |> Oauth.put_response_issuer(Oauth.request_issuer(conn))
      |> Oauth.restore_redirect_url(conn.assigns[:oauth_original_redirect_uri])

    conn
    |> Plug.Conn.delete_session(:oauth_consent_nonce)
    |> return_to_client(url)
  end

  @impl Boruta.Oauth.AuthorizeApplication
  def authorize_error(%Plug.Conn{} = conn, %Error{status: :unauthorized}) do
    conn
    |> put_session(:user_return_to, current_path(conn))
    |> redirect(to: ~p"/users/log-in")
  end

  def authorize_error(conn, %Error{format: format} = error) when not is_nil(format) do
    url =
      error
      |> Error.redirect_to_url()
      |> Oauth.put_response_issuer(Oauth.request_issuer(conn))
      |> Oauth.restore_redirect_url(conn.assigns[:oauth_original_redirect_uri])

    return_to_client(conn, url)
  end

  def authorize_error(conn, %Error{status: status, error: error, error_description: description}) do
    # Plain text: these errors cannot be sent back to the client's redirect
    # URI, and the description can echo request input.
    conn
    |> put_status(status)
    |> text("#{error}: #{description}")
  end

  @impl Boruta.Oauth.AuthorizeApplication
  def preauthorize_success(%{assigns: %{oauth_revision: _}} = conn, _response),
    do: {:prompt, conn}

  def preauthorize_success(conn, _response), do: consent_redirect(conn)

  defp consent_redirect(conn) do
    conn
    |> put_session(
      :oauth_authorize_params,
      Map.take(conn.query_params, Oauth.authorize_param_keys())
    )
    |> put_session(
      :oauth_original_redirect_uri,
      conn.assigns[:oauth_original_redirect_uri]
    )
    |> put_session(:oauth_identity_basis, conn.assigns[:oauth_identity_basis])
    # Consent returns to the endpoint the client called, so the code carries
    # that server's `iss` and an account endpoint keeps its resource binding.
    |> put_session(:oauth_authorize_path, conn.request_path)
    |> put_session(:oauth_revision, conn.assigns[:oauth_revision])
    |> put_session(:oauth_consent_nonce, consent_nonce())
    # A plain path, not ~p: with the MCP switch off the route does not exist, and
    # a verified route would then warn at compile time.
    |> redirect(to: "/oauth/consent")
  end

  @impl Boruta.Oauth.AuthorizeApplication
  def preauthorize_error(conn, error), do: authorize_error(conn, error)

  # See GoodBaseWeb.Oauth.AuthorizeHTML for why this is a page and not a 302.
  # The page links to `url`, so a scheme a browser would run (javascript:,
  # data:) or one no client registers is refused here, whatever is stored.
  defp return_to_client(conn, url) do
    if Oauth.client_redirect_url?(url, conn.assigns[:oauth_client]) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_root_layout(false)
      |> put_layout(false)
      |> put_view(html: GoodBaseWeb.Oauth.AuthorizeHTML)
      |> render(:redirect, url: url)
    else
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_status(:bad_request)
      |> text("invalid_request: the client's redirect_uri is not allowed")
    end
  end

  defp matching_redirect?(conn) do
    client = conn.assigns[:oauth_client]

    requested =
      conn.assigns[:oauth_original_redirect_uri] || Oauth.request_param(conn, "redirect_uri")

    is_struct(client, Boruta.Ecto.Client) and Oauth.redirect_matches_client?(client, requested)
  end

  defp remembered_grant?(conn, user, target) do
    just_allowed?(conn) or
      Oauth.skip_consent?(conn.assigns[:oauth_client], conn.query_params["resource"]) or
      unique_remembered_grant?(conn, user, target)
  end

  defp just_allowed?(conn) do
    nonce = Plug.Conn.get_session(conn, :oauth_consent_nonce)
    presented = conn.query_params["consent_ok"]

    is_binary(nonce) and nonce != "" and presented == nonce and
      get_session(conn, :oauth_authorize_params) ==
        Map.take(conn.query_params, Oauth.authorize_param_keys())
  end

  defp consent_nonce do
    16 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  end

  defp unique_remembered_grant?(conn, user, target) do
    Oauth.unique_identity?(conn.assigns[:oauth_identity_basis]) and
      Consent.granted?(
        user,
        conn.query_params["client_id"],
        requested_scopes(conn, target),
        conn.query_params["resource"]
      )
  end

  defp requested_scopes(conn, target) do
    Oauth.requested_scopes(conn.query_params["scope"], target)
  end

  defp invalid_scope(conn) do
    authorize_error(conn, %Error{
      status: :bad_request,
      error: :invalid_scope,
      error_description: "requested scope is invalid"
    })
  end

  defp invalid_client(conn) do
    authorize_error(conn, %Error{
      status: :bad_request,
      error: :invalid_client,
      error_description: "client_id is invalid"
    })
  end

  defp invalid_request(conn, description) do
    authorize_error(conn, %Error{
      status: :bad_request,
      error: :invalid_request,
      error_description: description
    })
  end

  defp invalid_target(conn) do
    authorize_error(conn, %Error{
      status: :bad_request,
      error: :invalid_target,
      error_description: "resource does not match this authorization server"
    })
  end
end
