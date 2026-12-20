defmodule GoodBaseWeb.Plugs.ApiAuth do
  @moduledoc """
  Bearer token authentication for JSON API requests.

      plug GoodBaseWeb.Plugs.ApiAuth, :require_api_auth

  Reads `Authorization: Bearer <token>` (case-insensitive scheme) and checks the
  token with `GoodBase.Credentials.authenticate_bearer/2`. Accepts:

    * a service account API key. It acts in its own account only, so it must
      not send `X-Goodbase-Account`.
    * an installation-wide admin API key owned by a confirmed superadmin. Its
      `:current_account` stays `nil` until `GoodBaseWeb.ApiAccess` resolves an
      explicitly selected account for an opted-in cross-account action.
    * an OAuth 2.1 access token for the `/api/v1` resource
      (`GoodBase.Oauth.api_url/0`), owned by a confirmed user and holding at
      least one API scope. Its `:current_account` and `:current_account_user`
      stay `nil` until `GoodBaseWeb.ApiAccess` resolves `X-Goodbase-Account`
      on account-scoped endpoints.

  On success it assigns:

    * `:current_auth` - the `t:GoodBase.Credentials.auth/0`.
    * `:current_service_credential`, `:current_admin_api_key` and
      `:current_oauth_token` - the credential in use, and `nil` for the other
      two. The OAuth map holds `client_id`, `scopes`, `expires_at` and `proof`.
    * `:current_scope`, `:current_user`, `:current_account` and
      `:current_account_user`. A service account has no user.

  A token that cannot be checked because the database is unreachable answers
  503, not 401: it may be valid.
  """
  import Plug.Conn
  import Phoenix.Controller, only: [json: 2, put_view: 2, render: 2]

  alias GoodBase.Accounts.Scope
  alias GoodBase.{Audit, Credentials, Oauth}
  alias GoodBaseWeb.BearerToken

  @behaviour Plug

  @account_header "x-goodbase-account"

  @impl Plug
  def init(:require_api_auth = mode), do: mode

  @impl Plug
  def call(conn, :require_api_auth) do
    if public_action?(conn), do: conn, else: require_token(conn)
  end

  defp public_action?(%{private: %{phoenix_router: router}} = conn) do
    case GoodBaseWeb.RouterRegistry.route_info(router, conn) do
      %{plug: controller, plug_opts: action} ->
        GoodBaseWeb.ApiAccess.rule(controller, action) == :public

      _ ->
        false
    end
  end

  defp public_action?(_), do: false

  defp require_token(conn) do
    case BearerToken.fetch(conn) do
      {:ok, token} -> authenticate_token(conn, token)
      _missing_or_invalid -> unauthorized(conn, nil)
    end
  end

  defp authenticate_token(conn, token) do
    opts = [channel: :api, resource: Oauth.api_url(), allow_admin_key: true, touch: false]

    case Credentials.authenticate_bearer(token, opts) do
      {:ok, %{kind: :human_oauth, scopes: []}} -> unauthorized(conn, "invalid_token")
      {:ok, auth} -> accept(conn, auth)
      {:error, :unavailable} -> unavailable(conn)
      {:error, _reason} -> unauthorized(conn, "invalid_token")
    end
  end

  # Use is recorded last, so a refused request never counts as use.
  defp accept(conn, auth) do
    if Scope.external_service?(auth.scope) and get_req_header(conn, @account_header) != [] do
      json_error(
        conn,
        :bad_request,
        "X-Goodbase-Account header is not allowed with service account credentials"
      )
    else
      Credentials.touch(auth)
      put_audit_metadata(auth)
      assign_auth(conn, auth)
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> unavailable(conn)
  end

  defp put_audit_metadata(%{kind: :human_oauth, oauth_info: %{client_id: id}}),
    do: Audit.put_request_metadata(%{"oauth_client_id" => id})

  defp put_audit_metadata(%{kind: :admin_api_key, admin_api_key: key, scope: scope}) do
    Audit.put_request_metadata(%{
      "admin_api_key" => %{
        "api_key_id" => key.id,
        "issuer_user_id" => scope.user.id,
        "cross_account" => key.cross_account
      }
    })
  end

  defp put_audit_metadata(_service), do: :ok

  defp assign_auth(conn, %{scope: scope} = auth) do
    service? = Scope.external_service?(scope)

    conn
    |> assign(:current_auth, auth)
    |> assign(:current_service_credential, if(service?, do: auth.credential))
    |> assign(:current_admin_api_key, auth.admin_api_key)
    |> assign(:current_oauth_token, if(auth.kind == :human_oauth, do: oauth_token(auth)))
    |> assign(:current_account_user, scope.account_user)
    |> assign(:current_user, scope.user)
    |> assign(:current_account, scope.account)
    # A service account's own loaders already ran. The :api loaders expect a user.
    |> assign(:current_scope, if(service?, do: scope, else: Scope.apply_loaders(scope, :api)))
  end

  defp oauth_token(%{oauth_info: info, scopes: scopes}),
    do: info |> Map.take([:client_id, :expires_at, :proof]) |> Map.put(:scopes, scopes)

  defp unauthorized(conn, oauth_error) do
    conn
    |> put_resp_header("www-authenticate", www_authenticate_header(oauth_error))
    |> error(:unauthorized, :"401")
  end

  defp www_authenticate_header(oauth_error) do
    parts = [~s|realm="api"|]

    parts =
      if is_binary(oauth_error),
        do: parts ++ [~s|error="#{oauth_error}"|],
        else: parts

    parts =
      if Oauth.enabled?(),
        do: parts ++ [~s|resource_metadata="#{Oauth.api_protected_resource_metadata_url()}"|],
        else: parts

    "Bearer " <> Enum.join(parts, ", ")
  end

  defp unavailable(conn), do: json_error(conn, :service_unavailable, "Authorization unavailable")

  defp error(conn, status, template) do
    conn
    |> put_status(status)
    |> put_view(json: GoodBaseWeb.ErrorView.for_format(:json))
    |> render(template)
    |> halt()
  end

  defp json_error(conn, status, detail) do
    conn
    |> put_status(status)
    |> json(%{errors: %{detail: detail}})
    |> halt()
  end
end
