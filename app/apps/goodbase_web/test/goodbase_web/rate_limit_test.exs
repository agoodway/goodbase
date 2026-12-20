defmodule GoodBaseWeb.RateLimitTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts
  alias GoodBase.Oauth
  alias GoodBase.RateLimit
  alias GoodBase.Repo
  alias GoodBaseWeb.MCPCase
  alias GoodBaseWeb.Plugs.RateLimit, as: RateLimitPlug

  setup do
    original = Application.get_env(:goodbase, RateLimit)
    RateLimit.reset()

    on_exit(fn ->
      RateLimit.reset()

      if original,
        do: Application.put_env(:goodbase, RateLimit, original),
        else: Application.delete_env(:goodbase, RateLimit)
    end)

    :ok
  end

  defp enable_buckets(buckets) do
    Application.put_env(:goodbase, RateLimit, enabled: true, buckets: buckets)
  end

  defp retry_after(conn) do
    [header] = get_resp_header(conn, "retry-after")
    String.to_integer(header)
  end

  describe "GoodBaseWeb.Plugs.RateLimit" do
    test "renders 429 JSON with Retry-After and halts when over limit" do
      enable_buckets(custom_json: [scale: 60_000, limit: 1])
      opts = RateLimitPlug.init(bucket: :custom_json, format: :json)

      conn1 = build_conn() |> RateLimitPlug.call(opts)
      refute conn1.halted

      conn2 = build_conn() |> RateLimitPlug.call(opts)
      assert conn2.halted
      assert json_response(conn2, 429) == %{"errors" => %{"detail" => "Too Many Requests"}}
      assert retry_after(conn2) >= 1
    end

    test "skips the check when :by returns nil" do
      enable_buckets(skip_test: [scale: 60_000, limit: 1])
      opts = RateLimitPlug.init(bucket: :skip_test, by: fn _conn -> nil end, format: :json)

      refute (build_conn() |> RateLimitPlug.call(opts)).halted
      refute (build_conn() |> RateLimitPlug.call(opts)).halted
    end

    test "supports custom format callback" do
      enable_buckets(custom_cb: [scale: 60_000, limit: 1])

      opts =
        RateLimitPlug.init(
          bucket: :custom_cb,
          format: fn conn, _ms ->
            conn |> put_status(:too_many_requests) |> Phoenix.Controller.text("slow down")
          end
        )

      refute (build_conn() |> RateLimitPlug.call(opts)).halted

      conn = build_conn() |> RateLimitPlug.call(opts)
      assert conn.halted
      assert text_response(conn, 429) == "slow down"
      assert retry_after(conn) >= 1
    end
  end

  describe "JSON API (/api/v1)" do
    test "counts a service account once across its keys, and each user through a client", %{
      conn: conn
    } do
      enable_buckets(api: [scale: 60_000, limit: 1])

      user = user_fixture()
      account = account_fixture()
      account_user_fixture(user, account, :member)
      service = service_account_fixture(account)

      api_conn = fn token ->
        conn
        |> put_req_header("accept", "application/json")
        |> put_req_header("authorization", "Bearer " <> token)
      end

      assert service
             |> service_account_api_key_fixture()
             |> api_conn.()
             |> get("/api/v1/me")
             |> json_response(200)

      denied = service |> service_account_api_key_fixture() |> api_conn.() |> get("/api/v1/me")
      assert json_response(denied, 429) == %{"errors" => %{"detail" => "Too Many Requests"}}
      assert retry_after(denied) >= 1

      other = service_account_api_key_fixture(account)
      assert json_response(get(api_conn.(other), "/api/v1/me"), 200)

      person =
        user
        |> oauth_access_token_fixture()
        |> api_conn.()
        |> put_req_header("x-goodbase-account", account.slug)

      assert json_response(get(person, "/api/v1/me"), 200)
      assert json_response(get(person, "/api/v1/me"), 429)

      # OpenAPI spec is not behind :api_authenticated.
      assert json_response(get(conn, "/api/v1/openapi"), 200)
    end
  end

  describe "OAuth token endpoints" do
    @describetag :mcp

    test "limits /oauth/token, /oauth/revoke, and /oauth/introspect by IP while leaving OPTIONS open",
         %{conn: conn} do
      enable_buckets(oauth_token: [scale: 60_000, limit: 2])

      json_conn = put_req_header(conn, "accept", "application/json")

      # Two hits reach the limit across the OAuth token endpoints for this IP.
      resp1 = post(json_conn, "/oauth/token", %{})
      assert resp1.status != 429

      resp2 = post(json_conn, "/oauth/revoke", %{})
      assert resp2.status != 429

      denied = post(json_conn, "/oauth/introspect", %{})

      assert json_response(denied, 429) == %{
               "error" => "rate_limited",
               "error_description" => "Too many requests. Please try again later."
             }

      assert retry_after(denied) >= 1

      # CORS preflight is not rate-limited.
      preflight = options(conn, "/oauth/token")
      assert preflight.status == 200
    end
  end

  describe "MCP endpoint" do
    @describetag :mcp
    @describetag :oauth
    test "limits per account and user with 429, Retry-After, and CORS headers" do
      :ok = Oauth.Provisioning.provision()
      enable_buckets(mcp: [scale: 60_000, limit: 1])

      user = user_fixture()
      account = account_fixture()
      account_user_fixture(user, account, :owner)
      token = GoodBaseWeb.OauthFlow.access_token(user, account)

      original_mcp = Application.get_env(:goodbase, GoodBase.MCP, [])

      Application.put_env(
        :goodbase,
        GoodBase.MCP,
        Keyword.put(original_mcp, :allowed_origins, ["https://client.example"])
      )

      on_exit(fn -> Application.put_env(:goodbase, GoodBase.MCP, original_mcp) end)

      body = MCPCase.call("whoami", 1)
      headers = [{"origin", "https://client.example"}]

      first = MCPCase.post_mcp(build_conn(), account, token, body, headers: headers)
      assert first.status == 200

      denied = MCPCase.post_mcp(build_conn(), account, token, body, headers: headers)

      assert json_response(denied, 429) == %{
               "error" => "rate_limited",
               "error_description" => "Too many requests. Please try again later."
             }

      assert retry_after(denied) >= 1
      assert get_resp_header(denied, "access-control-allow-origin") == ["https://client.example"]
    end
  end

  describe "POST /users/log-in" do
    test "limits password attempts by normalized email and by IP", %{conn: conn} do
      enable_buckets(
        login_ip: [scale: 60_000, limit: 10],
        login_email: [scale: 60_000, limit: 2]
      )

      # Different casing and whitespace share one :login_email bucket.
      conn1 =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => "  Alice@Example.com ", "password" => "wrong"}
        })

      assert redirected_to(conn1) == ~p"/users/log-in"

      conn2 =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => "alice@example.com", "password" => "wrong"}
        })

      assert redirected_to(conn2) == ~p"/users/log-in"

      denied =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => "ALICE@EXAMPLE.COM", "password" => "wrong"}
        })

      assert response(denied, 429)
      assert retry_after(denied) >= 1
    end

    test "limits magic-link token POSTs by IP without requiring an email", %{conn: conn} do
      enable_buckets(
        login_ip: [scale: 60_000, limit: 1],
        login_email: [scale: 60_000, limit: 10]
      )

      conn1 = post(conn, ~p"/users/log-in", %{"user" => %{"token" => "invalid"}})
      assert redirected_to(conn1) == ~p"/users/log-in"

      denied = post(conn, ~p"/users/log-in", %{"user" => %{"token" => "invalid"}})
      assert response(denied, 429)
      assert retry_after(denied) >= 1
    end
  end

  describe "UserLive.Login magic link requests" do
    test "flashes an error and stops sending emails once the limit is reached", %{conn: conn} do
      enable_buckets(
        magic_link_ip: [scale: 60_000, limit: 10],
        magic_link_email: [scale: 60_000, limit: 1]
      )

      user = user_fixture()
      {:ok, lv, _html} = live(conn, ~p"/users/log-in")

      {:ok, lv2, _html} =
        lv
        |> form("#login_form_magic", user: %{email: user.email})
        |> render_submit()
        |> follow_redirect(conn, ~p"/users/log-in")

      assert Repo.aggregate(GoodBase.Accounts.UserToken, :count) == 1

      html =
        lv2
        |> form("#login_form_magic", user: %{email: String.upcase(user.email)})
        |> render_submit()

      assert html =~ "Too many login link requests"
      assert Repo.aggregate(GoodBase.Accounts.UserToken, :count) == 1
    end
  end

  describe "UserLive.Registration" do
    test "flashes an error, keeps the form rendered, and blocks registration once limited", %{
      conn: conn
    } do
      enable_buckets(
        registration_ip: [scale: 60_000, limit: 1],
        registration_email: [scale: 60_000, limit: 10]
      )

      {:ok, lv, _html} = live(conn, ~p"/users/register")

      {:ok, _lv, _html} =
        lv
        |> form("#registration_form", user: %{email: unique_user_email()})
        |> render_submit()
        |> follow_redirect(conn, ~p"/users/log-in")

      {:ok, lv2, _html} = live(conn, ~p"/users/register")
      second_email = unique_user_email()

      html =
        lv2
        |> form("#registration_form", user: %{email: second_email})
        |> render_submit()

      assert html =~ "Too many registration attempts"
      assert has_element?(lv2, "#registration_form")
      refute Accounts.get_user_by_email(second_email)
    end
  end
end
