defmodule GoodBaseWeb.OauthTest do
  use GoodBaseWeb.ConnCase, async: false

  @moduletag :mcp
  @moduletag :oauth

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBaseWeb.OauthFlow
  import Phoenix.LiveViewTest

  alias Boruta.Ecto.Client
  alias Boruta.Oauth.Authorization.AccessToken
  alias GoodBase.Accounts
  alias GoodBase.Oauth
  alias GoodBaseWeb.MCPCase

  setup do
    :ok = Oauth.Provisioning.provision()
    %{user: user, account: account} = member_with_template_role("owner")
    %{user: user, account: account}
  end

  # The OAuth flow helpers (authorize/2, authorize_params/2, allow_consent/1,
  # client_redirect/1, token_response/3) are in GoodBaseWeb.OauthFlow, shared
  # with GoodBaseWeb.MCPCase.

  # What GR gives a user outside the account: a plain 400 invalid_target.
  defp assert_refused_as_non_member(conn) do
    assert response(conn, 400) =~ "invalid_target"
  end

  describe "discovery" do
    test "protected-resource metadata names the account's MCP URL and its own server", %{
      account: account
    } do
      resource = Oauth.account_mcp_url(account.slug)

      for path <- [
            "/.well-known/oauth-protected-resource/accounts/#{account.slug}/mcp",
            "/accounts/#{account.slug}/mcp/.well-known/oauth-protected-resource"
          ] do
        metadata = build_conn() |> get(path) |> json_response(200)

        assert metadata["resource"] == resource
        assert metadata["authorization_servers"] == [resource]
        assert metadata["scopes_supported"] == ["mcp:read", "mcp:write"]
      end
    end

    test "the account's metadata paths answer CORS preflight", %{account: account} do
      conn =
        options(
          build_conn(),
          "/accounts/#{account.slug}/mcp/.well-known/oauth-protected-resource"
        )

      assert response(conn, 200)
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    end

    test "an account's authorization-server metadata has account-scoped endpoints", %{
      account: account
    } do
      base = Oauth.issuer() <> "/accounts/#{account.slug}"

      # RFC 8414 path insertion of the issuer, and the suffix form some clients use.
      for path <- [
            "/.well-known/oauth-authorization-server/accounts/#{account.slug}/mcp",
            "/accounts/#{account.slug}/mcp/.well-known/oauth-authorization-server"
          ] do
        metadata = build_conn() |> get(path) |> json_response(200)

        assert metadata["issuer"] == Oauth.account_mcp_url(account.slug)
        assert metadata["authorization_endpoint"] == base <> "/oauth/authorize"
        assert metadata["token_endpoint"] == base <> "/oauth/token"
        assert metadata["registration_endpoint"] == Oauth.issuer() <> "/oauth/register"
        assert metadata["client_id_metadata_document_supported"] == true
        assert metadata["authorization_response_iss_parameter_supported"] == true
      end
    end

    test "protected-resource metadata for a suspended account is 404", %{conn: conn} do
      account = account_fixture()
      account |> Ecto.Changeset.change(status: :suspended) |> GoodBase.Repo.update!()

      assert conn
             |> get("/.well-known/oauth-protected-resource/accounts/#{account.slug}/mcp")
             |> response(404)
    end

    test "authorization-server metadata has no jwks_uri", %{conn: conn} do
      refute conn
             |> get("/.well-known/oauth-authorization-server")
             |> json_response(200)
             |> Map.has_key?("jwks_uri")
    end

    test "protected-resource metadata is a 404 for an unknown account" do
      conn = get(build_conn(), "/.well-known/oauth-protected-resource/accounts/nope/mcp")

      assert json_response(conn, 404)["error"] == "not_found"
    end

    test "authorization-server metadata lists the endpoints and requires PKCE S256" do
      metadata =
        build_conn() |> get("/.well-known/oauth-authorization-server") |> json_response(200)

      assert metadata["issuer"] == Oauth.issuer()
      assert metadata["authorization_endpoint"] == Oauth.issuer() <> "/oauth/authorize"
      assert metadata["token_endpoint"] == Oauth.issuer() <> "/oauth/token"
      assert metadata["registration_endpoint"] == Oauth.issuer() <> "/oauth/register"
      assert metadata["code_challenge_methods_supported"] == ["S256"]
      assert metadata["client_id_metadata_document_supported"] == true
      assert metadata["authorization_response_iss_parameter_supported"] == true
    end
  end

  describe "authorize" do
    test "a guest is sent to log in and brought back", %{account: account} do
      conn = get(build_conn(), "/oauth/authorize", authorize_params(account))

      assert redirected_to(conn) == "/users/log-in"
      assert get_session(conn, :user_return_to) =~ "/oauth/authorize?"
    end

    test "asks for consent, then returns a code with the state", %{user: user, account: account} do
      conn =
        user
        |> authorize(authorize_params(account, %{"state" => "xyz"}))
        |> allow_consent()

      assert %URI{host: "127.0.0.1", path: "/callback", query: query} = client_redirect(conn)
      assert %{"code" => code, "state" => "xyz", "iss" => iss} = URI.decode_query(query)
      assert code != ""
      assert iss == Oauth.issuer()
    end

    test "does not ask again once this client was allowed for this account", %{
      user: user,
      account: account
    } do
      client =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> post("/oauth/register", Jason.encode!(%{"redirect_uris" => [Oauth.redirect_uri()]}))
        |> json_response(201)

      params = authorize_params(account, %{"client_id" => client["client_id"]})
      user |> authorize(params) |> allow_consent()

      conn = authorize(user, params)

      assert %{"code" => _} =
               conn |> client_redirect() |> Map.fetch!(:query) |> URI.decode_query()

      # Another account of the same user is a different grant.
      other = account_fixture()
      account_user_fixture(user, other)
      conn = authorize(user, authorize_params(other, %{"client_id" => client["client_id"]}))
      assert redirected_to(conn) == "/oauth/consent"
    end

    test "the shared local client is asked for consent every time", %{
      user: user,
      account: account
    } do
      user |> authorize(authorize_params(account)) |> allow_consent()

      assert redirected_to(authorize(user, authorize_params(account))) == "/oauth/consent"
    end

    test "refuses an account the user does not belong to", %{user: user} do
      other = account_fixture()

      conn = authorize(user, authorize_params(other))

      assert_refused_as_non_member(conn)
    end

    test "authorize refuses a member without mcp:connect" do
      %{user: user, account: account} = member_with_custom_role(permissions: ["members:view"])

      conn = authorize(user, authorize_params(account))

      assert_refused_as_non_member(conn)
    end

    test "authorize accepts a member who holds mcp:connect through a custom role" do
      %{user: user, account: account} = member_with_custom_role(permissions: ["mcp:connect"])

      conn = authorize(user, authorize_params(account))

      assert redirected_to(conn) == "/oauth/consent"
    end

    test "refuses a resource that is not an account MCP URL", %{user: user, account: account} do
      conn = authorize(user, authorize_params(account, %{"resource" => Oauth.issuer() <> "/mcp"}))

      assert response(conn, 400) =~ "invalid_target"
    end

    test "refuses a request that mixes a known scope with an unknown one", %{
      user: user,
      account: account
    } do
      conn = authorize(user, authorize_params(account, %{"scope" => "mcp:read everything"}))

      assert response(conn, 400) =~ "invalid_scope"
    end

    test "requires PKCE S256", %{user: user, account: account} do
      conn = authorize(user, authorize_params(account, %{"code_challenge_method" => "plain"}))

      assert response(conn, 400) =~ "code_challenge_method must be S256"
    end
  end

  describe "consent" do
    defp consent_conn(user, account) do
      params = authorize_params(account)

      build_conn()
      |> log_in_user(user)
      |> put_session(:oauth_authorize_params, params)
      |> put_session(:oauth_consent_nonce, "nonce")
    end

    test "shows the account and scopes to a member who holds mcp:connect", %{
      user: user,
      account: account
    } do
      {:ok, view, html} = user |> consent_conn(account) |> live("/oauth/consent")

      assert html =~ account.name
      assert has_element?(view, "#oauth-consent-permission-mcp-read")
    end

    test "refuses a user who is not a member", %{user: user} do
      other = account_fixture()

      assert {:error, {:redirect, %{to: "/"}}} =
               user |> consent_conn(other) |> live("/oauth/consent")
    end

    test "refuses a member without mcp:connect" do
      %{user: user, account: account} = member_with_custom_role(permissions: ["members:view"])

      assert {:error, {:redirect, %{to: "/"}}} =
               user |> consent_conn(account) |> live("/oauth/consent")
    end

    test "allow is refused when the permission was taken away after the page loaded" do
      %{user: user, account: account} = member_with_custom_role(permissions: ["mcp:connect"])
      {:ok, view, _html} = user |> consent_conn(account) |> live("/oauth/consent")

      GoodBase.Repo.delete_all(GoodBase.Authorization.AccountUserRole)

      assert {:error, {:redirect, %{to: "/"}}} =
               view |> element("#oauth-consent-allow") |> render_click()
    end
  end

  describe "the way back to the client" do
    @javascript "javascript://evil.example/%0Aalert(document.domain)//"
    @cursor "cursor://anysphere.cursor-mcp/oauth/callback"

    # A client row whose redirect could not be stored through DCR or CIMD, as
    # an operator or an older version might have left it.
    defp client_with_redirect(redirect_uri) do
      %Client{}
      |> Client.create_changeset(%{
        name: "Forced",
        confidential: false,
        pkce: true,
        public_refresh_token: true,
        public_revoke: true,
        redirect_uris: [redirect_uri],
        authorize_scope: false,
        supported_grant_types: Oauth.public_grant_types(),
        metadata: %{"identity_basis" => "dcr"}
      })
      |> GoodBase.Repo.insert!()
    end

    defp deny_consent(user, account, client, redirect_uri) do
      params =
        authorize_params(account, %{
          "client_id" => client.id,
          "redirect_uri" => redirect_uri,
          "state" => "s1"
        })

      {:ok, view, _html} =
        build_conn()
        |> log_in_user(user)
        |> put_session(:oauth_authorize_params, params)
        |> put_session(:oauth_consent_nonce, "nonce")
        |> live("/oauth/consent")

      view |> element("#oauth-consent-deny") |> render_click()
    end

    test "the redirect page never renders a javascript: link", %{user: user, account: account} do
      client = client_with_redirect(@javascript)

      conn =
        user
        |> authorize(
          authorize_params(account, %{"client_id" => client.id, "redirect_uri" => @javascript})
        )
        |> allow_consent()

      body = response(conn, 400)
      refute body =~ "javascript"
      refute body =~ "oauth-redirect-continue"
      refute body =~ "http-equiv"
    end

    test "deny sends a javascript: redirect home, not to the client", %{
      user: user,
      account: account
    } do
      client = client_with_redirect(@javascript)

      assert {:error, {:redirect, %{to: "/"}}} =
               deny_consent(user, account, client, @javascript)
    end

    test "deny returns access_denied to an allowlisted custom-scheme redirect", %{
      user: user,
      account: account
    } do
      client = client_with_redirect(@cursor)

      assert {:error, {:redirect, %{to: to}}} = deny_consent(user, account, client, @cursor)

      assert %URI{scheme: "cursor", host: "anysphere.cursor-mcp", query: query} = URI.parse(to)

      assert URI.decode_query(query) == %{
               "error" => "access_denied",
               "state" => "s1",
               "iss" => Oauth.issuer()
             }
    end

    test "the redirect page sends the code to an allowlisted custom-scheme redirect", %{
      user: user,
      account: account
    } do
      client = client_with_redirect(@cursor)

      conn =
        user
        |> authorize(
          authorize_params(account, %{"client_id" => client.id, "redirect_uri" => @cursor})
        )
        |> allow_consent()

      assert %URI{scheme: "cursor", query: query} = client_redirect(conn)
      assert %{"code" => _} = URI.decode_query(query)
    end
  end

  describe "token" do
    test "only the issuing client can revoke an MCP token", %{user: user, account: account} do
      %{"access_token" => access, "refresh_token" => refresh} = token_response(user, account)
      call = MCPCase.call("whoami", 1)

      for value <- [access, refresh] do
        params = %{"client_id" => Oauth.spa_client_id(), "token" => value}
        assert post(build_conn(), "/oauth/revoke", params).status == 200
        assert MCPCase.post_mcp(build_conn(), account, access, call).status == 200
        assert {:ok, _} = AccessToken.authorize(refresh_token: refresh)
      end

      params = %{"client_id" => Oauth.client_id(), "token" => refresh}
      assert post(build_conn(), "/oauth/revoke", params).status == 200
      assert MCPCase.post_mcp(build_conn(), account, access, call).status == 401
      assert {:error, _} = AccessToken.authorize(refresh_token: refresh)
    end

    test "locking a membership invalidates its cached token, refresh and unused code", ctx do
      account = ctx.account
      resource = Oauth.account_mcp_url(account.slug)
      scope = account_scope_fixture(ctx.user, account)
      user = user_fixture()
      membership = account_user_fixture(user, account, :member)
      other = account_fixture()
      account_user_fixture(user, other, :member)
      other_token = access_token(user, other)
      %{"access_token" => access, "refresh_token" => refresh} = token_response(user, account)
      {verifier, challenge} = pkce_pair()

      code =
        user
        |> authorize(authorize_params(account, %{"code_challenge" => challenge}))
        |> allow_consent()
        |> code_from_redirect()

      call = MCPCase.call("whoami", 1)
      assert MCPCase.post_mcp(build_conn(), account, access, call).status == 200
      assert {:ok, _} = Accounts.lock_account_member(scope, membership.id)
      assert {:error, _} = AccessToken.authorize(value: access)
      assert {:error, _} = AccessToken.authorize(refresh_token: refresh)

      user |> authorize(authorize_params(account)) |> assert_refused_as_non_member()
      assert {:ok, _} = Accounts.unlock_account_member(scope, membership.id)

      assert MCPCase.post_mcp(build_conn(), account, access, call).status == 401
      assert MCPCase.post_mcp(build_conn(), other, other_token, call).status == 200

      for grant <- [
            %{"grant_type" => "refresh_token", "refresh_token" => refresh},
            %{
              "grant_type" => "authorization_code",
              "code" => code,
              "code_verifier" => verifier,
              "redirect_uri" => Oauth.redirect_uri()
            }
          ] do
        params = Map.merge(grant, %{"client_id" => Oauth.client_id(), "resource" => resource})
        assert build_conn() |> post("/oauth/token", params) |> json_response(400)
      end

      new_token = access_token(user, account)
      assert MCPCase.post_mcp(build_conn(), account, new_token, call).status == 200
    end

    test "token exchange rejects a locked member even if credential rows still exist", ctx do
      account = ctx.account
      resource = Oauth.account_mcp_url(account.slug)
      user = user_fixture()
      membership = account_user_fixture(user, account, :member)
      %{"refresh_token" => refresh} = token_response(user, account)
      {verifier, challenge} = pkce_pair()

      code =
        user
        |> authorize(authorize_params(account, %{"code_challenge" => challenge}))
        |> allow_consent()
        |> code_from_redirect()

      GoodBase.Repo.update!(Ecto.Changeset.change(membership, locked_at: DateTime.utc_now()))

      for grant <- [
            %{"grant_type" => "refresh_token", "refresh_token" => refresh},
            %{
              "grant_type" => "authorization_code",
              "code" => code,
              "code_verifier" => verifier,
              "redirect_uri" => Oauth.redirect_uri()
            }
          ] do
        params = Map.merge(grant, %{"client_id" => Oauth.client_id(), "resource" => resource})
        body = build_conn() |> post("/oauth/token", params) |> json_response(400)
        assert body["error"] == "invalid_grant"
      end
    end

    test "the code cannot be redeemed for a different account", %{user: user, account: account} do
      other = account_fixture()
      account_user_fixture(user, other)
      {verifier, challenge} = pkce_pair()

      code =
        user
        |> authorize(authorize_params(account, %{"code_challenge" => challenge}))
        |> allow_consent()
        |> code_from_redirect()

      conn =
        post(build_conn(), "/oauth/token", %{
          "grant_type" => "authorization_code",
          "code" => code,
          "redirect_uri" => Oauth.redirect_uri(),
          "client_id" => Oauth.client_id(),
          "code_verifier" => verifier,
          "resource" => Oauth.account_mcp_url(other.slug)
        })

      assert json_response(conn, 400)["error"] == "invalid_target"
    end

    test "a refresh token yields a new token for the same account", %{
      user: user,
      account: account
    } do
      %{"refresh_token" => refresh, "scope" => "mcp:read mcp:write"} =
        token_response(user, account)

      refreshed =
        build_conn()
        |> post("/oauth/token", %{
          "grant_type" => "refresh_token",
          "refresh_token" => refresh,
          "client_id" => Oauth.client_id(),
          "resource" => Oauth.account_mcp_url(account.slug)
        })
        |> json_response(200)

      assert refreshed["access_token"] not in [nil, ""]
      assert refreshed["scope"] == "mcp:read mcp:write"
    end
  end

  describe "account-scoped endpoints" do
    defp account_authorize(user, account, params) do
      build_conn()
      |> log_in_user(user)
      |> get("/accounts/#{account.slug}/oauth/authorize", params)
    end

    defp account_token(account, params) do
      post(build_conn(), "/accounts/#{account.slug}/oauth/token", params)
    end

    # A client that never sends RFC 8707 resource.
    defp code_without_resource(user, account, challenge) do
      params =
        account
        |> authorize_params(%{"code_challenge" => challenge, "state" => "s1"})
        |> Map.delete("resource")

      conn = user |> account_authorize(account, params) |> allow_consent()
      %URI{query: query} = client_redirect(conn)
      URI.decode_query(query)
    end

    test "authorize and token bind to the account without a resource parameter", %{
      user: user,
      account: account
    } do
      {verifier, challenge} = pkce_pair()
      %{"code" => code, "iss" => iss} = code_without_resource(user, account, challenge)

      assert iss == Oauth.account_mcp_url(account.slug)

      whoami = MCPCase.call("whoami", 1)
      assert MCPCase.post_mcp(build_conn(), account, code, whoami).status == 401

      body =
        account
        |> account_token(%{
          "grant_type" => "authorization_code",
          "code" => code,
          "redirect_uri" => Oauth.redirect_uri(),
          "client_id" => Oauth.client_id(),
          "code_verifier" => verifier
        })
        |> json_response(200)

      # The token works on this account's MCP endpoint, and only there.
      token = body["access_token"]

      assert %{"result" => %{"structuredContent" => _}} =
               build_conn()
               |> GoodBaseWeb.MCPCase.post_mcp(account, token, whoami)
               |> json_response(200)

      other = account_fixture()
      account_user_fixture(user, other)
      assert build_conn() |> GoodBaseWeb.MCPCase.post_mcp(other, token, whoami) |> response(401)

      refreshed =
        account
        |> account_token(%{
          "grant_type" => "refresh_token",
          "refresh_token" => body["refresh_token"],
          "client_id" => Oauth.client_id()
        })
        |> json_response(200)

      assert refreshed["access_token"] not in [nil, ""]
    end

    test "a code from one account cannot be redeemed at another account's token endpoint", %{
      user: user,
      account: account
    } do
      other = account_fixture()
      account_user_fixture(user, other)
      {verifier, challenge} = pkce_pair()
      %{"code" => code} = code_without_resource(user, account, challenge)

      conn =
        account_token(other, %{
          "grant_type" => "authorization_code",
          "code" => code,
          "redirect_uri" => Oauth.redirect_uri(),
          "client_id" => Oauth.client_id(),
          "code_verifier" => verifier
        })

      assert json_response(conn, 400)["error"] == "invalid_target"
    end

    test "an account endpoint refuses a resource naming another account", %{
      user: user,
      account: account
    } do
      other = account_fixture()
      account_user_fixture(user, other)

      conn =
        account_authorize(
          user,
          account,
          authorize_params(account, %{"resource" => Oauth.account_mcp_url(other.slug)})
        )

      assert response(conn, 400) =~ "invalid_target"

      conn =
        account_token(account, %{
          "grant_type" => "refresh_token",
          "refresh_token" => "anything",
          "client_id" => Oauth.client_id(),
          "resource" => Oauth.account_mcp_url(other.slug)
        })

      assert json_response(conn, 400)["error"] == "invalid_target"
    end

    test "the shared endpoint still requires a resource", %{user: user, account: account} do
      conn = authorize(user, Map.delete(authorize_params(account), "resource"))
      assert response(conn, 400) =~ "invalid_target"
    end

    test "deny on an account endpoint sends that account's iss", %{user: user, account: account} do
      params = authorize_params(account, %{"state" => "s1"})

      {:ok, view, _html} =
        build_conn()
        |> log_in_user(user)
        |> put_session(:oauth_authorize_params, params)
        |> put_session(:oauth_authorize_path, "/accounts/#{account.slug}/oauth/authorize")
        |> live("/oauth/consent")

      assert {:error, {:redirect, %{to: to}}} =
               view |> element("#oauth-consent-deny") |> render_click()

      assert %{"error" => "access_denied", "iss" => iss} =
               to |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert iss == Oauth.account_mcp_url(account.slug)
    end
  end

  describe "dynamic client registration" do
    defp register(body) do
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/oauth/register", Jason.encode!(body))
    end

    test "registers a public client with a loopback redirect" do
      client =
        %{"client_name" => "Inspector", "redirect_uris" => ["http://127.0.0.1:6274/callback"]}
        |> register()
        |> json_response(201)

      assert client["token_endpoint_auth_method"] == "none"
      assert client["redirect_uris"] == ["http://127.0.0.1:6274/callback"]
      assert %{} = Oauth.get_client(client["client_id"])
    end

    test "refuses a redirect that is neither loopback nor allowlisted" do
      conn = register(%{"redirect_uris" => ["https://evil.example/callback"]})

      assert json_response(conn, 400)["error"] == "invalid_redirect_uri"
    end

    test "refuses a body over the limit" do
      conn =
        register(%{
          "client_name" => String.duplicate("a", 20_000),
          "redirect_uris" => ["http://127.0.0.1/callback"]
        })

      assert json_response(conn, 400)["error"] == "invalid_client_metadata"
    end
  end
end
