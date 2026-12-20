defmodule GoodBaseWeb.OauthFlow do
  @moduledoc """
  Test helpers that drive the real OAuth flow for an account's MCP URL:
  authorize as a signed-in user, click Allow on the consent screen, and
  exchange the code with PKCE at the token endpoint.

  Shared by `GoodBaseWeb.OauthTest` and `GoodBaseWeb.MCPCase`. The local
  client must be provisioned (`GoodBase.Oauth.Provisioning.provision/0`).
  """

  import ExUnit.Assertions
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias GoodBase.Oauth

  @endpoint GoodBaseWeb.Endpoint

  @doc "A PKCE `{verifier, S256 challenge}` pair."
  @spec pkce_pair() :: {String.t(), String.t()}
  def pkce_pair do
    verifier = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)
    {verifier, challenge}
  end

  @doc """
  Authorize request params for the local client and `account`'s MCP URL,
  merged with `overrides`. Asks for `mcp:read` unless overridden.
  """
  @spec authorize_params(map(), map()) :: map()
  def authorize_params(account, overrides \\ %{}) do
    {_verifier, challenge} = pkce_pair()

    Map.merge(
      %{
        "response_type" => "code",
        "client_id" => Oauth.client_id(),
        "redirect_uri" => Oauth.redirect_uri(),
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "scope" => "mcp:read",
        "resource" => Oauth.account_mcp_url(account.slug)
      },
      overrides
    )
  end

  @doc """
  Authorize request params for the local client and `/admin/mcp`,
  merged with `overrides`. Asks for `mcp:read` unless overridden.
  """
  @spec admin_authorize_params(map()) :: map()
  def admin_authorize_params(overrides \\ %{}) do
    {_verifier, challenge} = pkce_pair()

    Map.merge(
      %{
        "response_type" => "code",
        "client_id" => Oauth.client_id(),
        "redirect_uri" => Oauth.redirect_uri(),
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "scope" => "mcp:read",
        "resource" => Oauth.admin_mcp_url()
      },
      overrides
    )
  end

  @doc "GETs `path` (default `/oauth/authorize`) with `params` as the signed-in `user`."
  @spec authorize(GoodBase.Accounts.User.t(), map(), String.t()) :: Plug.Conn.t()
  def authorize(user, params, path \\ "/oauth/authorize") do
    build_conn() |> GoodBaseWeb.ConnCase.log_in_user(user) |> get(path, params)
  end

  @doc "Clicks Allow on the consent screen an authorize request redirected to."
  @spec allow_consent(Plug.Conn.t()) :: Plug.Conn.t()
  def allow_consent(conn) do
    assert redirected_to(conn) == "/oauth/consent"
    {:ok, view, _html} = conn |> recycle() |> live("/oauth/consent")

    {:error, {:redirect, %{to: authorize_path}}} =
      view |> element("#oauth-consent-allow") |> render_click()

    conn |> recycle() |> get(authorize_path)
  end

  @doc "Where the authorize page sends the browser: the client's redirect URI with its query."
  @spec client_redirect(Plug.Conn.t()) :: URI.t()
  def client_redirect(conn) do
    [url] =
      conn
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.query("#oauth-redirect-continue")
      |> LazyHTML.attribute("href")

    URI.parse(url)
  end

  @doc "The authorization code handed back to the client."
  @spec code_from_redirect(Plug.Conn.t()) :: String.t()
  def code_from_redirect(conn) do
    conn |> client_redirect() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("code")
  end

  @doc """
  Runs the whole flow as `user` for `account` and returns the token endpoint's
  JSON response.

  Options: `:scope` (default `"mcp:read mcp:write"`).
  """
  @spec token_response(GoodBase.Accounts.User.t(), map(), keyword()) :: map()
  def token_response(user, account, opts \\ []) do
    {verifier, challenge} = pkce_pair()
    resource = Oauth.account_mcp_url(account.slug)

    code =
      user
      |> authorize(
        authorize_params(account, %{
          "code_challenge" => challenge,
          "scope" => Keyword.get(opts, :scope, "mcp:read mcp:write")
        })
      )
      |> allow_consent()
      |> code_from_redirect()

    build_conn()
    |> post("/oauth/token", %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => Oauth.redirect_uri(),
      "client_id" => Oauth.client_id(),
      "code_verifier" => verifier,
      "resource" => resource
    })
    |> json_response(200)
  end

  @doc "Like `token_response/3`, but returns only the access token."
  @spec access_token(GoodBase.Accounts.User.t(), map(), keyword()) :: String.t()
  def access_token(user, account, opts \\ []) do
    token_response(user, account, opts)["access_token"]
  end

  @doc """
  Runs the full OAuth flow as `user` for `/admin/mcp` through
  `/admin/oauth/authorize` and `/admin/oauth/token` (without an account or
  explicit `resource` parameter) and returns the token JSON response.

  Options: `:scope` (default `"mcp:read mcp:write"`).
  """
  @spec admin_token_response(GoodBase.Accounts.User.t(), keyword()) :: map()
  def admin_token_response(user, opts \\ []) do
    {verifier, challenge} = pkce_pair()

    params =
      admin_authorize_params(%{
        "code_challenge" => challenge,
        "scope" => Keyword.get(opts, :scope, "mcp:read mcp:write")
      })
      |> Map.delete("resource")

    code =
      user
      |> authorize(params, "/admin/oauth/authorize")
      |> allow_consent()
      |> code_from_redirect()

    build_conn()
    |> post("/admin/oauth/token", %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => Oauth.redirect_uri(),
      "client_id" => Oauth.client_id(),
      "code_verifier" => verifier
    })
    |> json_response(200)
  end

  @doc "Like `admin_token_response/2`, but returns only the access token."
  @spec admin_access_token(GoodBase.Accounts.User.t(), keyword()) :: String.t()
  def admin_access_token(user, opts \\ []) do
    admin_token_response(user, opts)["access_token"]
  end

  @doc """
  Authorize request params for the dev SPA client and `/api/v1`, merged with
  `overrides`. Asks for `api:read api:write` unless overridden.
  """
  @spec api_authorize_params(map()) :: map()
  def api_authorize_params(overrides \\ %{}) do
    {_verifier, challenge} = pkce_pair()

    Map.merge(
      %{
        "response_type" => "code",
        "client_id" => Oauth.spa_client_id(),
        "redirect_uri" => Oauth.spa_redirect_uri(),
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "scope" => "api:read api:write",
        "resource" => Oauth.api_url()
      },
      overrides
    )
  end

  @doc """
  Runs the full OAuth 2.1 + PKCE flow as `user` for `/api/v1` using the dev SPA
  client and returns the token endpoint's JSON response.

  Options: `:scope` (default `"api:read api:write"`).
  """
  @spec api_token_response(GoodBase.Accounts.User.t(), keyword()) :: map()
  def api_token_response(user, opts \\ []) do
    {verifier, challenge} = pkce_pair()
    resource = Oauth.api_url()

    code =
      user
      |> authorize(
        api_authorize_params(%{
          "code_challenge" => challenge,
          "scope" => Keyword.get(opts, :scope, "api:read api:write")
        })
      )
      |> allow_consent()
      |> code_from_redirect()

    build_conn()
    |> post("/oauth/token", %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => Oauth.spa_redirect_uri(),
      "client_id" => Oauth.spa_client_id(),
      "code_verifier" => verifier,
      "resource" => resource
    })
    |> json_response(200)
  end

  @doc "Like `api_token_response/2`, but returns only the access token."
  @spec api_access_token(GoodBase.Accounts.User.t(), keyword()) :: String.t()
  def api_access_token(user, opts \\ []) do
    api_token_response(user, opts)["access_token"]
  end
end
