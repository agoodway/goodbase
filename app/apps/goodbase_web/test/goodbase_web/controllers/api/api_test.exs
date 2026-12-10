defmodule GoodBaseWeb.ApiTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts
  alias GoodBase.Accounts.ApiKey
  alias GoodBaseWeb.ApiAccess

  setup do
    user = user_fixture()
    account = account_fixture(%{name: "Acme Corp"})
    account_user = account_user_fixture(user, account, :member)
    %{user: user, account: account, account_user: account_user}
  end

  defp token(ctx, attrs \\ %{}) do
    {:ok, {_key, token}} =
      Accounts.create_api_key(ctx.account_user, Enum.into(attrs, %{name: "Key"}))

    token
  end

  defp api(conn, token) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
  end

  defp unauthorized(conn) do
    assert json_response(conn, 401) == %{
             "errors" => %{"detail" => "Unauthorized - valid API key required"}
           }
  end

  describe "GET /api/v1/me" do
    test "describes the key, its user, account and permissions", %{conn: conn} = ctx do
      body = conn |> api(token(ctx)) |> get("/api/v1/me") |> json_response(200)

      assert body["data"]["user"] == %{
               "id" => ctx.user.id,
               "email" => ctx.user.email,
               "time_zone" => nil
             }

      assert body["data"]["account"] == %{
               "id" => ctx.account.id,
               "name" => "Acme Corp",
               "slug" => ctx.account.slug,
               "time_zone" => "Etc/UTC"
             }

      assert %{"name" => "Key", "scopes" => ["api:read"]} = body["data"]["api_key"]
      assert body["data"]["owner"] == false
      assert "members:view" in body["data"]["permissions"]
      refute "members:invite" in body["data"]["permissions"]
      refute body |> Jason.encode!() =~ "token_hash"
    end

    test "matches the OpenAPI spec", %{conn: conn} = ctx do
      body = conn |> api(token(ctx)) |> get("/api/v1/me") |> json_response(200)

      OpenApiSpex.TestAssertions.assert_schema(body, "MeResponse", GoodBaseWeb.ApiSpec.spec())
    end

    test "records that the key was used", %{conn: conn} = ctx do
      conn |> api(token(ctx)) |> get("/api/v1/me") |> json_response(200)

      assert [%{last_used_at: %DateTime{}}] = Accounts.list_api_keys(ctx.account_user)
    end

    test "401 without a key, with a bad one, or with another scheme", %{conn: conn} = ctx do
      conn |> put_req_header("accept", "application/json") |> get("/api/v1/me") |> unauthorized()
      conn |> api("pk_nope") |> get("/api/v1/me") |> unauthorized()

      conn
      |> put_req_header("authorization", "Basic " <> token(ctx))
      |> get("/api/v1/me")
      |> unauthorized()
    end

    test "401 for a revoked key", %{conn: conn} = ctx do
      token = token(ctx)
      [api_key] = Accounts.list_api_keys(ctx.account_user)
      {:ok, _} = Accounts.revoke_api_key(api_key)

      conn |> api(token) |> get("/api/v1/me") |> unauthorized()
    end

    test "401 when the account is suspended", %{conn: conn} = ctx do
      token = token(ctx)
      GoodBase.Repo.update!(Ecto.Changeset.change(ctx.account, status: :suspended))

      conn |> api(token) |> get("/api/v1/me") |> unauthorized()
    end

    test "401 when the user never confirmed their email", %{conn: conn} = ctx do
      user = unconfirmed_user_fixture()
      account_user = account_user_fixture(user, ctx.account, :member)

      conn |> api(token(%{account_user: account_user})) |> get("/api/v1/me") |> unauthorized()
    end

    test "403 when the member's roles lack api_keys:use", %{conn: conn} do
      account = account_fixture()
      account_user = account_user_fixture(user_fixture(), account, nil)
      {:ok, {_key, token}} = Accounts.create_api_key(account_user, %{name: "Key"})

      assert conn |> api(token) |> get("/api/v1/me") |> json_response(403) == %{
               "errors" => %{"detail" => "Forbidden - insufficient permissions"}
             }
    end

    test "a session cookie is not an API credential", %{conn: conn} = ctx do
      conn |> log_in_user(ctx.user) |> get("/api/v1/me") |> unauthorized()
    end

    test "403 naming the scope for a key without api:read", %{conn: conn} = ctx do
      conn = conn |> api(token(ctx, %{scopes: ["api:write"]})) |> get("/api/v1/me")

      assert json_response(conn, 403) == %{
               "errors" => %{"detail" => "Forbidden - insufficient permissions"}
             }

      assert get_resp_header(conn, "www-authenticate") ==
               [~s|Bearer error="insufficient_scope", scope="api:read"|]
    end

    test "a token from before keys had scopes still works", %{conn: conn} = ctx do
      token = "pk_" <> (32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false))

      GoodBase.Repo.insert!(%ApiKey{
        name: "Legacy",
        scopes: ["api:read"],
        token_prefix: String.slice(token, 0, 12),
        token_hash: ApiKey.hash_token(token),
        account_user_id: ctx.account_user.id
      })

      assert %{"data" => _} = conn |> api(token) |> get("/api/v1/me") |> json_response(200)
    end
  end

  describe "GET and PATCH /api/v1/me/preferences" do
    test "reads, updates, and clears the caller's time zone preference", %{conn: conn} = ctx do
      write_token = token(ctx, %{scopes: ["api:read", "api:write"]})

      body = conn |> api(write_token) |> get("/api/v1/me/preferences") |> json_response(200)
      assert body["data"] == %{"time_zone" => nil, "effective_time_zone" => "Etc/UTC"}

      OpenApiSpex.TestAssertions.assert_schema(
        body,
        "UserPreferencesResponse",
        GoodBaseWeb.ApiSpec.spec()
      )

      updated =
        conn
        |> api(write_token)
        |> patch("/api/v1/me/preferences", %{time_zone: "America/New_York"})
        |> json_response(200)

      assert updated["data"] == %{
               "time_zone" => "America/New_York",
               "effective_time_zone" => "America/New_York"
             }

      cleared =
        conn
        |> api(write_token)
        |> patch("/api/v1/me/preferences", %{time_zone: nil})
        |> json_response(200)

      assert cleared["data"] == %{"time_zone" => nil, "effective_time_zone" => "Etc/UTC"}
    end

    test "rejects invalid time zones and requires api:write to update", %{conn: conn} = ctx do
      read_token = token(ctx, %{scopes: ["api:read"]})
      write_token = token(ctx, %{scopes: ["api:read", "api:write"]})

      assert conn
             |> api(read_token)
             |> patch("/api/v1/me/preferences", %{time_zone: "Europe/London"})
             |> json_response(403)

      error =
        conn
        |> api(write_token)
        |> patch("/api/v1/me/preferences", %{time_zone: "Mars/Olympus"})
        |> json_response(422)

      assert %{"errors" => %{"time_zone" => ["is not a known time zone"]}} = error
    end
  end

  describe "GET and PATCH /api/v1/account/settings" do
    test "members can read settings but need account:manage to update", %{conn: conn} = ctx do
      member_token = token(ctx, %{scopes: ["api:read", "api:write"]})

      body = conn |> api(member_token) |> get("/api/v1/account/settings") |> json_response(200)
      assert body["data"] == %{"time_zone" => "Etc/UTC"}

      OpenApiSpex.TestAssertions.assert_schema(
        body,
        "AccountSettingsResponse",
        GoodBaseWeb.ApiSpec.spec()
      )

      assert conn
             |> api(member_token)
             |> patch("/api/v1/account/settings", %{time_zone: "America/Chicago"})
             |> json_response(403)
    end

    test "admins can update the account time zone and invalid values return 422", %{conn: conn} do
      admin = user_fixture()
      account = account_fixture(%{name: "Admin Corp"})
      account_user = account_user_fixture(admin, account, :admin)

      {:ok, {_key, admin_token}} =
        Accounts.create_api_key(account_user, %{
          name: "Admin key",
          scopes: ["api:read", "api:write"]
        })

      updated =
        conn
        |> api(admin_token)
        |> patch("/api/v1/account/settings", %{time_zone: "America/Chicago"})
        |> json_response(200)

      assert updated["data"] == %{"time_zone" => "America/Chicago"}
      assert Accounts.get_account(account.id).time_zone == "America/Chicago"

      prefs =
        conn
        |> api(admin_token)
        |> get("/api/v1/me/preferences")
        |> json_response(200)

      assert prefs["data"] == %{
               "time_zone" => nil,
               "effective_time_zone" => "America/Chicago"
             }

      error =
        conn
        |> api(admin_token)
        |> patch("/api/v1/account/settings", %{time_zone: "Mars/Olympus"})
        |> json_response(422)

      assert %{"errors" => %{"time_zone" => ["is not a known time zone"]}} = error
    end
  end

  describe "ApiAccess.validate_routes/1" do
    defmodule NoAccessController do
      use GoodBaseWeb, :controller
      def index(conn, _params), do: json(conn, %{})
    end

    defmodule RuledController do
      use GoodBaseWeb, :controller
      use GoodBaseWeb.ApiAccess

      access(:index, scope: :read, permission: "members:view")
      access(:unknown, scope: :write, permission: "nope:nope")

      def index(conn, _params), do: json(conn, %{})
      def unknown(conn, _params), do: json(conn, %{})
      def unruled(conn, _params), do: json(conn, %{})
    end

    defp route(controller, action) do
      %{verb: :get, path: "/api/v1/x", plug: controller, plug_opts: action}
    end

    test "passes the app's own routes" do
      assert ApiAccess.validate_routes() == :ok
    end

    test "passes a ruled action" do
      assert ApiAccess.validate_routes([route(RuledController, :index)]) == :ok
    end

    test "covers upstream's keyed routes and leaves out the open ones" do
      paths = Enum.map(ApiAccess.keyed_routes(), & &1.path)

      assert "/api/v1/me" in paths
      refute "/api/v1/openapi" in paths
      refute "/api/v1/docs" in paths
      refute "/api/v1/*path" in paths
    end

    test "refuses a controller that does not use ApiAccess" do
      assert {:error, message} = ApiAccess.validate_routes([route(NoAccessController, :index)])
      assert message =~ "does not `use GoodBaseWeb.ApiAccess`"
    end

    test "refuses an action with no rule" do
      assert {:error, message} = ApiAccess.validate_routes([route(RuledController, :unruled)])
      assert message =~ "RuledController.unruled, which has no access rule"

      assert_raise ArgumentError, ~r/no access rule/, fn ->
        ApiAccess.validate_routes!([route(RuledController, :unruled)])
      end
    end

    test "refuses a permission outside the catalog" do
      assert {:error, message} = ApiAccess.validate_routes([route(RuledController, :unknown)])
      assert message =~ ~s|needs permission "nope:nope"|
    end

    test "the plug refuses to run an action with no rule", %{conn: conn} do
      conn =
        conn
        |> Plug.Conn.put_private(:phoenix_controller, RuledController)
        |> Plug.Conn.put_private(:phoenix_action, :unruled)

      assert_raise ArgumentError, ~r/no access rule/, fn -> ApiAccess.call(conn, []) end
    end

    test "the plug answers 401 when nothing authenticated first", %{conn: conn} do
      conn =
        conn
        |> Phoenix.Controller.put_format("json")
        |> Plug.Conn.put_private(:phoenix_controller, RuledController)
        |> Plug.Conn.put_private(:phoenix_action, :index)
        |> ApiAccess.call([])

      assert conn.halted
      unauthorized(conn)
    end
  end

  describe "access/2" do
    test "needs a scope and a permission, once per action" do
      for body <- [
            "access :index, permission: nil",
            "access :index, scope: :admin, permission: nil",
            "access :index, scope: :read",
            "access :index, scope: :read, permission: nil\naccess :index, scope: :read, permission: nil"
          ] do
        assert_raise ArgumentError, fn ->
          Code.compile_string("""
          defmodule GoodBaseWeb.ApiTest.Bad#{System.unique_integer([:positive])} do
            use GoodBaseWeb, :controller
            use GoodBaseWeb.ApiAccess
            #{body}
          end
          """)
        end
      end
    end
  end

  describe "documentation" do
    test "GET /api/v1/openapi serves the spec without a key", %{conn: conn} do
      spec = conn |> get("/api/v1/openapi") |> json_response(200)

      assert spec["openapi"] =~ "3."
      assert spec["components"]["securitySchemes"]["bearerAuth"]["scheme"] == "bearer"
      assert spec["security"] == [%{"bearerAuth" => []}]
      assert %{"get" => %{"operationId" => _}} = spec["paths"]["/api/v1/me"]
      assert spec["paths"]["/api/v1/me"]["get"]["x-access"] == %{"scope" => "api:read"}
      assert spec["info"]["description"] =~ "x-access"
      assert Map.has_key?(spec["components"]["schemas"], "MeResponse")
    end

    test "GET /api/v1/docs serves Swagger UI pointed at the spec", %{conn: conn} do
      html = conn |> get("/api/v1/docs") |> response(200)

      assert html =~ "swagger-ui"
      assert html =~ "/api/v1/openapi"
    end
  end

  describe "CORS" do
    test "answers a preflight from an allowed origin", %{conn: conn} do
      conn =
        conn
        |> put_req_header("origin", "http://allowed.test")
        |> put_req_header("access-control-request-method", "GET")
        |> put_req_header("access-control-request-headers", "authorization")
        |> options("/api/v1/me")

      assert conn.status == 204
      assert get_resp_header(conn, "access-control-allow-origin") == ["http://allowed.test"]
      assert [headers] = get_resp_header(conn, "access-control-allow-headers")
      assert headers =~ "Authorization"
      assert get_resp_header(conn, "access-control-allow-credentials") == []
    end

    test "adds the header to a real response, for an allowed origin only", %{conn: conn} = ctx do
      token = token(ctx)

      allowed =
        conn |> api(token) |> put_req_header("origin", "http://allowed.test") |> get("/api/v1/me")

      other =
        conn |> api(token) |> put_req_header("origin", "http://evil.test") |> get("/api/v1/me")

      assert get_resp_header(allowed, "access-control-allow-origin") == ["http://allowed.test"]
      assert get_resp_header(other, "access-control-allow-origin") == []
    end

    test "reads the allowed origins on each request, not when the router compiles" do
      assert GoodBaseWeb.ApiCors.origins() == ["http://allowed.test"]
      assert is_function(GoodBaseWeb.ApiCors.options()[:origin], 0)
    end
  end

  describe "JSON errors" do
    test "the fallback controller renders tagged errors", %{conn: conn} do
      conn = Phoenix.Controller.put_format(conn, "json")

      for {error, status} <- [not_found: 404, forbidden: 403, unauthorized: 401] do
        conn = GoodBaseWeb.FallbackController.call(conn, {:error, error})
        assert %{"errors" => %{"detail" => _}} = json_response(conn, status)
      end

      {:error, changeset} = Accounts.create_account(%{})
      conn = GoodBaseWeb.FallbackController.call(conn, {:error, changeset})
      assert %{"errors" => %{"name" => ["can't be blank"]}} = json_response(conn, 422)
    end

    test "an unknown API path answers 404 in JSON", %{conn: conn} do
      conn = conn |> put_req_header("accept", "application/json") |> get("/api/v1/nope")
      assert json_response(conn, 404) == %{"errors" => %{"detail" => "Not Found"}}
    end
  end
end
