defmodule GoodBaseWeb.Api.V1.ApiOauthTest do
  use GoodBaseWeb.ConnCase, async: false

  @moduletag :oauth

  import ExUnit.CaptureLog
  import GoodBase.AccountsFixtures
  import GoodBase.OauthHelpers
  import GoodBaseWeb.OauthFlow
  import Phoenix.LiveViewTest

  alias Boruta.Ecto.TokenStore
  alias Boruta.Oauth.Token
  alias GoodBase.Oauth
  alias GoodBase.Oauth.{Consent, Grants, Provisioning, TokenResource}
  alias GoodBase.Repo

  setup do
    :ok = Provisioning.provision()
    :ok
  end

  defp user_with_account_fixture do
    user = user_fixture()
    account = account_fixture()
    _au = account_user_fixture(user, account, :owner)
    {user, account}
  end

  describe "discovery metadata & CORS" do
    test "GET /.well-known/oauth-protected-resource/api/v1 returns RFC 9728 metadata", %{
      conn: conn
    } do
      body = conn |> get("/.well-known/oauth-protected-resource/api/v1") |> json_response(200)

      assert body["resource"] == Oauth.api_url()
      assert body["authorization_servers"] == [Oauth.issuer()]
      assert body["scopes_supported"] == ["api:read", "api:write"]
      assert body["bearer_methods_supported"] == ["header"]
    end

    test "OPTIONS /oauth/revoke returns 200 for CORS preflight", %{conn: conn} do
      conn =
        conn
        |> put_req_header("origin", "http://localhost:3000")
        |> put_req_header("access-control-request-method", "POST")
        |> options("/oauth/revoke")

      assert conn.status == 200
    end
  end

  test "tokens, codes and client keys stay out of the debug log" do
    {user, account} = user_with_account_fixture()
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      capture_log(fn ->
        Logger.configure(level: :debug)

        registration = %{
          "client_name" => "Logged client",
          "redirect_uris" => ["http://127.0.0.1/callback"],
          "token_endpoint_auth_method" => "none"
        }

        assert build_conn()
               |> put_req_header("content-type", "application/json")
               |> post("/oauth/register", Jason.encode!(registration))
               |> json_response(201)

        first = api_token_response(user)

        second =
          build_conn()
          |> post("/oauth/token", %{
            "grant_type" => "refresh_token",
            "refresh_token" => first["refresh_token"],
            "client_id" => Oauth.spa_client_id(),
            "resource" => Oauth.api_url()
          })
          |> json_response(200)

        assert build_conn()
               |> put_req_header("authorization", "Bearer " <> second["access_token"])
               |> put_req_header("x-goodbase-account", account.slug)
               |> get("/api/v1/me")
               |> json_response(200)

        for token <- [second["refresh_token"], second["access_token"]] do
          assert build_conn()
                 |> post("/oauth/revoke", %{
                   "token" => token,
                   "client_id" => Oauth.spa_client_id()
                 })
                 |> response(200)
        end

        Logger.configure(level: level)
      end)

    for statement <- [
          ~s(INSERT INTO "oauth_clients"),
          ~s(INSERT INTO "oauth_tokens"),
          ~s(UPDATE "oauth_tokens"),
          ~s(FROM "oauth_tokens")
        ] do
      assert log =~ statement
    end

    tokens = Repo.all(Boruta.Ecto.Token)
    assert length(tokens) == 3

    secrets =
      Enum.flat_map(tokens, &[&1.value, &1.refresh_token]) ++
        Enum.map(Repo.all(Boruta.Ecto.Client), & &1.secret)

    for secret <- secrets, is_binary(secret), do: refute(log =~ secret)
    refute log =~ "PRIVATE KEY"
  end

  describe "OAuth 2.1 + PKCE flow for /api/v1" do
    test "authorizes via consent screen, exchanges code, refreshes with rotation, and revokes",
         %{conn: conn} do
      {user, account} = user_with_account_fixture()
      {verifier, challenge} = pkce_pair()

      auth_conn =
        authorize(
          user,
          api_authorize_params(%{
            "code_challenge" => challenge,
            "state" => "spa-state-1"
          })
        )

      assert redirected_to(auth_conn) == "/oauth/consent"
      {:ok, view, html} = auth_conn |> recycle() |> live("/oauth/consent")
      assert has_element?(view, "#oauth-consent-title", "Sign in to GoodBase Web (dev)?")
      assert has_element?(view, "#oauth-consent-allow", "Continue")
      assert has_element?(view, "#oauth-consent-deny", "Cancel")
      refute has_element?(view, "#oauth-consent-permissions")
      refute has_element?(view, "#oauth-consent-details")
      refute html =~ "Requested permissions"
      refute html =~ "Connection details"

      consent_doc = auth_conn |> recycle() |> get("/oauth/consent") |> html_response(200)

      root_menu =
        consent_doc |> LazyHTML.from_document() |> LazyHTML.query("#root-menu") |> LazyHTML.text()

      refute root_menu =~ "Dashboard"
      refute root_menu =~ "Settings"
      refute root_menu =~ "Log out"

      {:error, {:redirect, %{to: authorize_path}}} =
        view |> element("#oauth-consent-allow") |> render_click()

      redirect_uri = auth_conn |> recycle() |> get(authorize_path) |> client_redirect()
      query = URI.decode_query(redirect_uri.query)
      assert query["state"] == "spa-state-1"
      assert query["iss"] == Oauth.issuer()
      code = query["code"]

      assert build_conn()
             |> put_req_header("authorization", "Bearer #{code}")
             |> put_req_header("x-goodbase-account", account.slug)
             |> get("/api/v1/me")
             |> response(401)

      tokens =
        conn
        |> post("/oauth/token", %{
          "grant_type" => "authorization_code",
          "code" => code,
          "redirect_uri" => Oauth.spa_redirect_uri(),
          "client_id" => Oauth.spa_client_id(),
          "code_verifier" => verifier,
          "resource" => Oauth.api_url()
        })
        |> json_response(200)

      assert is_binary(tokens["access_token"])
      assert is_binary(tokens["refresh_token"])

      me =
        build_conn()
        |> put_req_header("authorization", "Bearer #{tokens["access_token"]}")
        |> put_req_header("x-goodbase-account", account.slug)
        |> get("/api/v1/me")
        |> json_response(200)

      grant_id = TokenResource.get_by_value(tokens["access_token"]).api_grant_id
      assert me["data"]["principal_kind"] == "user"
      assert me["data"]["service_account"] == nil
      assert me["data"]["credential"]["kind"] == "human_oauth"
      assert me["data"]["credential"]["grant_id"] == grant_id
      assert Enum.sort(me["data"]["credential"]["scopes"]) == ["api:read", "api:write"]
      assert me["data"]["user"]["id"] == user.id
      assert me["data"]["account"]["slug"] == account.slug

      refreshed =
        build_conn()
        |> post("/oauth/token", %{
          "grant_type" => "refresh_token",
          "refresh_token" => tokens["refresh_token"],
          "client_id" => Oauth.spa_client_id(),
          "resource" => Oauth.api_url()
        })
        |> json_response(200)

      assert refreshed["access_token"] != tokens["access_token"]
      assert refreshed["refresh_token"] != tokens["refresh_token"]

      refreshed_me =
        build_conn()
        |> put_req_header("authorization", "Bearer #{refreshed["access_token"]}")
        |> put_req_header("x-goodbase-account", account.slug)
        |> get("/api/v1/me")
        |> json_response(200)

      assert refreshed_me["data"]["credential"]["grant_id"] == grant_id

      row = TokenResource.get_by_value(refreshed["access_token"])
      topic = "api_socket:oauth:#{row.api_grant_id}:1"
      Phoenix.PubSub.subscribe(GoodBase.PubSub, topic)

      revoke_conn =
        build_conn()
        |> post("/oauth/revoke", %{
          "token" => refreshed["access_token"],
          "client_id" => Oauth.spa_client_id()
        })

      assert revoke_conn.status == 200
      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect", payload: %{}}

      failed_conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{refreshed["access_token"]}")
        |> put_req_header("x-goodbase-account", account.slug)
        |> get("/api/v1/me")

      assert failed_conn.status == 401
    end

    test "POST /oauth/revoke deactivates grant in active_grant? and Grants.list_api" do
      {user, _account} = user_with_account_fixture()
      tokens = api_token_response(user, scope: "api:read")
      client_id = Oauth.spa_client_id()
      Consent.revoke_for_client(client_id)

      assert TokenResource.active_grant?(user.id, client_id, Oauth.api_url())
      assert [%{client_id: ^client_id}] = Grants.list_api(user)

      revoke_conn =
        build_conn()
        |> post("/oauth/revoke", %{
          "token" => tokens["access_token"],
          "client_id" => client_id
        })

      assert revoke_conn.status == 200
      refute TokenResource.active_grant?(user.id, client_id, Oauth.api_url())
      assert Grants.list_api(user) == []
    end

    test "blank scope on refresh_token is rejected and empty stored token scope fails closed" do
      {user, account} = user_with_account_fixture()
      tokens = api_token_response(user, scope: "api:read")

      for blank_scope <- ["", "   "] do
        conn =
          build_conn()
          |> post("/oauth/token", %{
            "grant_type" => "refresh_token",
            "refresh_token" => tokens["refresh_token"],
            "client_id" => Oauth.spa_client_id(),
            "resource" => Oauth.api_url(),
            "scope" => blank_scope
          })

        assert conn.status == 400
        assert json_response(conn, 400)["error"] == "invalid_scope"
      end

      assert {:error, :invalid_scope} = Oauth.granted_scopes(nil, :api)
      assert {:error, :invalid_scope} = Oauth.granted_scopes("", :api)
      assert {:error, :invalid_scope} = Oauth.granted_scopes("   ", :api)
      assert {:error, :invalid_scope} = Oauth.granted_scopes("mcp:read", :api)
      assert {:ok, ["api:read"]} = Oauth.granted_scopes("api:read", :api)

      raw_token = tokens["access_token"]

      GoodBase.Repo.query!(
        "UPDATE oauth_tokens SET scope = '' WHERE value = $1",
        [raw_token]
      )

      TokenStore.invalidate(%Token{
        type: "access_token",
        scope: "",
        value: raw_token,
        refresh_token: tokens["refresh_token"]
      })

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{raw_token}")
        |> put_req_header("x-goodbase-account", account.slug)
        |> patch("/api/v1/me/preferences", %{time_zone: "UTC"})

      assert conn.status == 401
    end

    test "expired refresh tokens do not keep active_grant? or Grants.list_api active" do
      {user, _account} = user_with_account_fixture()
      tokens = api_token_response(user, scope: "api:read")
      client_id = Oauth.spa_client_id()
      Consent.revoke_for_client(client_id)

      assert TokenResource.active_grant?(user.id, client_id, Oauth.api_url())
      assert [%{client_id: ^client_id}] = Grants.list_api(user)

      GoodBase.Repo.query!(
        """
        UPDATE oauth_tokens
        SET expires_at = $1,
            inserted_at = NOW() - INTERVAL '365 days'
        WHERE value = $2
        """,
        [System.system_time(:second) - 60, tokens["access_token"]]
      )

      refute TokenResource.active_grant?(user.id, client_id, Oauth.api_url())
      assert Grants.list_api(user) == []
    end

    test "first-party pre-registered SPA client with skip_consent: true bypasses consent for /api/v1" do
      spa_id = Ecto.UUID.generate()

      put_oauth_env(
        spa_clients: [
          %{
            id: spa_id,
            name: "First-Party Web",
            redirect_uris: ["https://spa.example.com/auth/callback"],
            skip_consent: true
          }
        ]
      )

      assert :ok = Provisioning.provision()

      {user, _account} = user_with_account_fixture()
      {_verifier, challenge} = pkce_pair()

      conn =
        authorize(
          user,
          api_authorize_params(%{
            "client_id" => spa_id,
            "redirect_uri" => "https://spa.example.com/auth/callback",
            "code_challenge" => challenge
          })
        )

      assert conn.status == 200
      assert is_binary(code_from_redirect(conn))
    end

    test "skip_consent? requires /api/v1 resource and preregistered identity basis" do
      spa_id = Ecto.UUID.generate()

      put_oauth_env(
        spa_clients: [
          %{
            id: spa_id,
            name: "First-Party Web",
            redirect_uris: ["https://spa.example.com/auth/callback"],
            skip_consent: true
          }
        ]
      )

      assert :ok = Provisioning.provision()

      {user, account} = user_with_account_fixture()
      {_verifier, challenge} = pkce_pair()

      mcp_conn =
        authorize(
          user,
          authorize_params(account, %{
            "client_id" => spa_id,
            "redirect_uri" => "https://spa.example.com/auth/callback",
            "code_challenge" => challenge
          })
        )

      assert redirected_to(mcp_conn) == "/oauth/consent"

      {:ok, dcr_client} =
        Oauth.register_dynamic_client(%{"redirect_uris" => ["http://127.0.0.1/dcr-cb"]})

      dcr_with_flag =
        dcr_client
        |> Ecto.Changeset.change(
          metadata: Map.put(dcr_client.metadata || %{}, "skip_consent", true)
        )
        |> GoodBase.Repo.update!()

      dcr_conn =
        authorize(
          user,
          api_authorize_params(%{
            "client_id" => dcr_with_flag.id,
            "redirect_uri" => "http://127.0.0.1/dcr-cb",
            "code_challenge" => challenge
          })
        )

      assert redirected_to(dcr_conn) == "/oauth/consent"
    end

    test "unconfirmed users are rejected at /oauth/authorize, /oauth/token refresh, and /api/v1/me" do
      {user, account} = user_with_account_fixture()
      tokens = api_token_response(user, scope: "api:read")

      unconfirmed =
        user
        |> Ecto.Changeset.change(confirmed_at: nil)
        |> GoodBase.Repo.update!()

      {_verifier, challenge} = pkce_pair()

      auth_conn =
        authorize(
          unconfirmed,
          api_authorize_params(%{"code_challenge" => challenge})
        )

      assert auth_conn.status == 400

      refresh_conn =
        build_conn()
        |> post("/oauth/token", %{
          "grant_type" => "refresh_token",
          "refresh_token" => tokens["refresh_token"],
          "client_id" => Oauth.spa_client_id(),
          "resource" => Oauth.api_url()
        })

      assert refresh_conn.status == 400
      assert json_response(refresh_conn, 400)["error"] == "invalid_grant"

      api_conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{tokens["access_token"]}")
        |> put_req_header("x-goodbase-account", account.slug)
        |> get("/api/v1/me")

      assert api_conn.status == 401
    end

    test "non-SPA client targeting /api/v1 keeps permissions, connection details, and root nav" do
      {user, _account} = user_with_account_fixture()
      {_verifier, challenge} = pkce_pair()

      auth_conn =
        authorize(
          user,
          api_authorize_params(%{
            "client_id" => Oauth.client_id(),
            "redirect_uri" => Oauth.redirect_uri(),
            "code_challenge" => challenge
          })
        )

      assert redirected_to(auth_conn) == "/oauth/consent"
      {:ok, view, html} = auth_conn |> recycle() |> live("/oauth/consent")
      assert html =~ "via the API?"
      assert has_element?(view, "#oauth-consent-permissions")
      assert has_element?(view, "#oauth-consent-details")
      assert html =~ "API destination"
      assert html =~ Oauth.api_url()
      assert html =~ "Read via API"
      assert html =~ "Write via API"

      consent_doc = auth_conn |> recycle() |> get("/oauth/consent") |> html_response(200)

      root_menu =
        consent_doc |> LazyHTML.from_document() |> LazyHTML.query("#root-menu") |> LazyHTML.text()

      assert root_menu =~ "Dashboard"
      assert root_menu =~ "Settings"
      assert root_menu =~ "Log out"
    end

    test "user app can customize SPA consent copy via :oauth_spa_consent config" do
      previous = Application.get_env(:goodbase_web, :oauth_spa_consent)

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:goodbase_web, :oauth_spa_consent),
          else: Application.put_env(:goodbase_web, :oauth_spa_consent, previous)
      end)

      Application.put_env(:goodbase_web, :oauth_spa_consent,
        title: fn %{client_name: name} -> "Welcome to #{name}" end,
        subtitle: "Approve sign-in to continue.",
        allow_label: "Sign in",
        deny_label: "Go back"
      )

      {user, _account} = user_with_account_fixture()
      {_verifier, challenge} = pkce_pair()

      spa_conn =
        authorize(user, api_authorize_params(%{"code_challenge" => challenge}))

      assert redirected_to(spa_conn) == "/oauth/consent"
      {:ok, view, _html} = spa_conn |> recycle() |> live("/oauth/consent")
      assert has_element?(view, "#oauth-consent-title", "Welcome to GoodBase Web (dev)")
      assert has_element?(view, "#oauth-consent-identity", "Approve sign-in to continue.")
      assert has_element?(view, "#oauth-consent-allow", "Sign in")
      assert has_element?(view, "#oauth-consent-deny", "Go back")

      non_spa_conn =
        authorize(
          user,
          api_authorize_params(%{
            "client_id" => Oauth.client_id(),
            "redirect_uri" => Oauth.redirect_uri(),
            "code_challenge" => challenge
          })
        )

      {:ok, non_spa_view, _html} = non_spa_conn |> recycle() |> live("/oauth/consent")
      assert has_element?(non_spa_view, "#oauth-consent-title", "via the API?")
      assert has_element?(non_spa_view, "#oauth-consent-allow", "Allow access")
      assert has_element?(non_spa_view, "#oauth-consent-deny", "Deny")
    end
  end

  describe "strict channel isolation between MCP and /api/v1" do
    test "MCP token is rejected on /api/v1 endpoints with 401" do
      {user, account} = user_with_account_fixture()
      mcp_token = access_token(user, account, scope: "mcp:read mcp:write")

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{mcp_token}")
        |> put_req_header("x-goodbase-account", account.slug)
        |> get("/api/v1/me")

      assert conn.status == 401
      [www_auth] = get_resp_header(conn, "www-authenticate")
      assert www_auth =~ "invalid_token"
      assert www_auth =~ Oauth.api_protected_resource_metadata_url()
    end

    test "API token is rejected on MCP endpoints with 401" do
      {user, account} = user_with_account_fixture()
      api_token = api_access_token(user, scope: "api:read api:write")

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{api_token}")
        |> put_req_header("accept", "application/json, text/event-stream")
        |> post("/accounts/#{account.slug}/mcp", %{})

      assert conn.status == 401
    end

    test "requesting mcp:read for /api/v1 or api:read for MCP returns invalid_scope" do
      {user, account} = user_with_account_fixture()

      conn1 =
        authorize(user, api_authorize_params(%{"scope" => "mcp:read"}))

      assert conn1.status == 400
      assert conn1.resp_body =~ "invalid_scope"

      conn2 =
        authorize(user, authorize_params(account, %{"scope" => "api:read"}))

      assert conn2.status == 400
      assert conn2.resp_body =~ "invalid_scope"
    end
  end

  describe "GET /api/v1/accounts and account header enforcement" do
    test "OAuth lists active accounts and excludes suspended, locked, or non-member accounts" do
      {user, account_a} = user_with_account_fixture()
      account_b = account_fixture(%{name: "Beta Corp"})
      account_user_fixture(user, account_b, :member)
      _other_account = account_fixture(%{name: "Not Member"})

      suspended = account_fixture(%{name: "Suspended Corp"})
      account_user_fixture(user, suspended, :member)
      suspended |> Ecto.Changeset.change(status: :suspended) |> GoodBase.Repo.update!()

      locked_account = account_fixture(%{name: "Locked Corp"})
      locked_au = account_user_fixture(user, locked_account, :member)

      locked_au
      |> Ecto.Changeset.change(locked_at: DateTime.utc_now())
      |> GoodBase.Repo.update!()

      token = api_access_token(user, scope: "api:read")

      body =
        build_conn()
        |> put_req_header("authorization", "Bearer #{token}")
        |> get("/api/v1/accounts")
        |> json_response(200)

      slugs = Enum.map(body["data"], & &1["slug"])
      assert account_a.slug in slugs
      assert account_b.slug in slugs
      refute suspended.slug in slugs
      refute locked_account.slug in slugs
      assert length(slugs) == 2

      by_slug = Map.new(body["data"], &{&1["slug"], &1})
      assert by_slug[account_a.slug]["owner"] == true
      assert by_slug[account_b.slug]["owner"] == false
    end

    test "OAuth rejects X-Goodbase-Account on user_scoped /api/v1/accounts with 400" do
      {user, account} = user_with_account_fixture()
      token = api_access_token(user, scope: "api:read")

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{token}")
        |> put_req_header("x-goodbase-account", account.slug)
        |> get("/api/v1/accounts")

      assert conn.status == 400
      assert json_response(conn, 400)["errors"]["detail"] =~ "user-scoped"
    end

    test "OAuth account-scoped requests enforce X-Goodbase-Account, membership, scopes, and permissions" do
      {user, account} = user_with_account_fixture()
      other_account = account_fixture()
      read_only_token = api_access_token(user, scope: "api:read")

      missing =
        build_conn()
        |> put_req_header("authorization", "Bearer #{read_only_token}")
        |> get("/api/v1/me")

      assert missing.status == 400

      non_member =
        build_conn()
        |> put_req_header("authorization", "Bearer #{read_only_token}")
        |> put_req_header("x-goodbase-account", other_account.slug)
        |> get("/api/v1/me")

      assert non_member.status == 404

      no_write =
        build_conn()
        |> put_req_header("authorization", "Bearer #{read_only_token}")
        |> put_req_header("x-goodbase-account", account.slug)
        |> patch("/api/v1/me/preferences", %{time_zone: "UTC"})

      assert no_write.status == 403
      [www_auth] = get_resp_header(no_write, "www-authenticate")
      assert www_auth =~ ~s(error="insufficient_scope")
      assert www_auth =~ ~s(scope="api:write")
    end
  end

  describe "Connected apps in /users/settings" do
    test "lists API OAuth grants and revoking deletes tokens and broadcasts disconnect", %{
      conn: conn
    } do
      {user, account} = user_with_account_fixture()
      token = api_access_token(user, scope: "api:read api:write")

      assert [%{client_id: client_id}] = Grants.list_api(user)
      assert client_id == Oauth.spa_client_id()

      row = TokenResource.get_by_value(token)
      topic = "api_socket:oauth:#{row.api_grant_id}:1"
      Phoenix.PubSub.subscribe(GoodBase.PubSub, topic)

      {:ok, view, html} = conn |> log_in_user(user) |> live(~p"/users/settings")
      assert html =~ "Connected apps"
      assert html =~ "GoodBase Web (dev)"

      view |> element("#revoke-api-grant-#{client_id}") |> render_click()
      view |> element("#revoke-api-grant-confirm") |> render_click()

      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect", payload: %{}}
      assert Grants.list_api(user) == []

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{token}")
        |> put_req_header("x-goodbase-account", account.slug)
        |> get("/api/v1/me")

      assert conn.status == 401
    end
  end
end
