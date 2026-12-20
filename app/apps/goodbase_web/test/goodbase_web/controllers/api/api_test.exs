defmodule GoodBaseWeb.ApiTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures, only: [account_scope_fixture: 2]

  alias GoodBase.{Accounts, Repo}
  alias GoodBaseWeb.ApiAccess

  setup do
    user = user_fixture()
    account = account_fixture(%{name: "Acme Corp"})
    account_user = account_user_fixture(user, account, :member)
    %{user: user, account: account, account_user: account_user}
  end

  defp token(ctx, opts \\ [scopes: ["api:read"]]), do: oauth_access_token_fixture(ctx.user, opts)

  defp api(conn, token, %{account: account}) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("x-goodbase-account", account.slug)
  end

  defp unauthorized(conn) do
    assert json_response(conn, 401) == %{
             "errors" => %{"detail" => "Unauthorized - valid credential required"}
           }
  end

  describe "GET /api/v1/me" do
    test "describes the user, account, credential and permissions", %{conn: conn} = ctx do
      %{token: token, grant: grant, client: client} =
        oauth_access_fixture(ctx.user, scopes: ["api:read"])

      data = conn |> api(token, ctx) |> get("/api/v1/me") |> json_response(200) |> Map.get("data")

      assert data["principal_kind"] == "user"
      assert data["service_account"] == nil

      assert data["user"] == %{
               "id" => ctx.user.id,
               "email" => ctx.user.email,
               "time_zone" => nil
             }

      assert data["account"] == %{
               "id" => ctx.account.id,
               "name" => "Acme Corp",
               "slug" => ctx.account.slug,
               "time_zone" => "Etc/UTC"
             }

      assert {:ok, _, 0} = DateTime.from_iso8601(data["credential"]["expires_at"])

      assert Map.delete(data["credential"], "expires_at") == %{
               "kind" => "human_oauth",
               "id" => grant.id,
               "grant_id" => grant.id,
               "name" => client.name,
               "scopes" => ["api:read"]
             }

      assert data["owner"] == false
      assert "members:view" in data["permissions"]
      refute "members:invite" in data["permissions"]
      refute Jason.encode!(data) =~ token
    end

    test "matches the OpenAPI spec", %{conn: conn} = ctx do
      body = conn |> api(token(ctx), ctx) |> get("/api/v1/me") |> json_response(200)

      OpenApiSpex.TestAssertions.assert_schema(body, "MeResponse", GoodBaseWeb.ApiSpec.spec())
    end

    test "401 without a token, with a bad one, or with another scheme", %{conn: conn} = ctx do
      conn |> put_req_header("accept", "application/json") |> get("/api/v1/me") |> unauthorized()

      for bad <- ["nope", "sk_sa_nope", "sk_adm_nope", "gbsa_sec_nope", <<"a", 0xFF>>] do
        conn |> api(bad, ctx) |> get("/api/v1/me") |> unauthorized()
      end

      conn
      |> put_req_header("authorization", "Basic " <> token(ctx))
      |> get("/api/v1/me")
      |> unauthorized()
    end

    test "401 for a token revoked or expired in the database", %{conn: conn} = ctx do
      %{token: revoked, row: row} = oauth_access_fixture(ctx.user)
      assert conn |> api(revoked, ctx) |> get("/api/v1/me") |> json_response(200)
      Repo.update!(Ecto.Changeset.change(row, revoked_at: DateTime.utc_now()))
      conn |> api(revoked, ctx) |> get("/api/v1/me") |> unauthorized()

      expired = token(ctx, expires_in: -10)
      conn |> api(expired, ctx) |> get("/api/v1/me") |> unauthorized()
    end

    test "503, not 401, when the token cannot be checked", %{conn: conn} = ctx do
      token = token(ctx)

      # Every query on this connection now fails, until the test rolls back.
      Repo.query!("SET LOCAL search_path TO pg_temp")
      conn = conn |> api(token, ctx) |> get("/api/v1/me")

      assert json_response(conn, 503) == %{
               "errors" => %{"detail" => "Authorization unavailable"}
             }

      assert get_resp_header(conn, "www-authenticate") == []
    end

    for table <- ~w(accounts account_users account_user_roles account_profile_config) do
      test "503, not 500, when #{table} cannot be read for a valid token", ctx do
        token = token(ctx)
        assert build_conn() |> api(token, ctx) |> get("/api/v1/me") |> json_response(200)

        # An empty temporary table hides the real one from this connection only.
        Repo.query!("CREATE TEMP TABLE #{unquote(table)} ()")
        Repo.query!("DISCARD PLANS")
        conn = build_conn() |> api(token, ctx) |> get("/api/v1/me")

        assert json_response(conn, 503) == %{
                 "errors" => %{"detail" => "Authorization unavailable"}
               }

        assert conn.halted
        assert get_resp_header(conn, "www-authenticate") == []
      end
    end

    test "a membership lock closes one account without affecting another", ctx do
      owner = user_fixture()
      account_user_fixture(owner, ctx.account, :owner)
      scope = account_scope_fixture(owner, ctx.account)
      other = account_fixture()
      account_user_fixture(ctx.user, other, :member)
      token = token(ctx)

      assert {:ok, _} = Accounts.lock_account_member(scope, ctx.account_user.id)
      assert build_conn() |> api(token, ctx) |> get("/api/v1/me") |> json_response(404)

      assert build_conn()
             |> api(token, %{account: other})
             |> get("/api/v1/me")
             |> json_response(200)
             |> get_in(["data", "account", "id"]) == other.id

      assert {:ok, _} = Accounts.unlock_account_member(scope, ctx.account_user.id)

      assert build_conn()
             |> api(token, ctx)
             |> get("/api/v1/me")
             |> json_response(200)
             |> get_in(["data", "account", "id"]) == ctx.account.id
    end

    test "404 when the account is suspended", %{conn: conn} = ctx do
      Repo.update!(Ecto.Changeset.change(ctx.account, status: :suspended))

      assert conn |> api(token(ctx), ctx) |> get("/api/v1/me") |> json_response(404)
    end

    test "401 when the user never confirmed their email", %{conn: conn} = ctx do
      user = unconfirmed_user_fixture()
      account_user_fixture(user, ctx.account, :member)

      conn |> api(token(%{user: user}), ctx) |> get("/api/v1/me") |> unauthorized()
    end

    test "a member with no role may use it", %{conn: conn} do
      account = account_fixture()
      user = user_fixture()
      account_user_fixture(user, account, nil)

      body =
        conn
        |> api(token(%{user: user}), %{account: account})
        |> get("/api/v1/me")
        |> json_response(200)

      assert body["data"]["permissions"] == []
    end

    test "a session cookie is not an API credential", %{conn: conn} = ctx do
      conn |> log_in_user(ctx.user) |> get("/api/v1/me") |> unauthorized()
    end

    test "403 naming the scope for a token without api:read", %{conn: conn} = ctx do
      conn = conn |> api(token(ctx, scopes: ["api:write"]), ctx) |> get("/api/v1/me")

      assert json_response(conn, 403) == %{
               "errors" => %{"detail" => "Forbidden - insufficient permissions"}
             }

      assert get_resp_header(conn, "www-authenticate") ==
               [~s|Bearer error="insufficient_scope", scope="api:read"|]
    end
  end

  describe "GET and PATCH /api/v1/me/preferences" do
    test "reads, updates, and clears the caller's time zone preference", %{conn: conn} = ctx do
      write_token = token(ctx, scopes: ["api:read", "api:write"])

      body = conn |> api(write_token, ctx) |> get("/api/v1/me/preferences") |> json_response(200)
      assert body["data"] == %{"time_zone" => nil, "effective_time_zone" => "Etc/UTC"}

      OpenApiSpex.TestAssertions.assert_schema(
        body,
        "UserPreferencesResponse",
        GoodBaseWeb.ApiSpec.spec()
      )

      updated =
        conn
        |> api(write_token, ctx)
        |> patch("/api/v1/me/preferences", %{time_zone: "America/New_York"})
        |> json_response(200)

      assert updated["data"] == %{
               "time_zone" => "America/New_York",
               "effective_time_zone" => "America/New_York"
             }

      cleared =
        conn
        |> api(write_token, ctx)
        |> patch("/api/v1/me/preferences", %{time_zone: nil})
        |> json_response(200)

      assert cleared["data"] == %{"time_zone" => nil, "effective_time_zone" => "Etc/UTC"}
    end

    test "rejects invalid time zones and requires api:write to update", %{conn: conn} = ctx do
      read_token = token(ctx)
      write_token = token(ctx, scopes: ["api:read", "api:write"])

      assert conn
             |> api(read_token, ctx)
             |> patch("/api/v1/me/preferences", %{time_zone: "Europe/London"})
             |> json_response(403)

      error =
        conn
        |> api(write_token, ctx)
        |> patch("/api/v1/me/preferences", %{time_zone: "Mars/Olympus"})
        |> json_response(422)

      assert %{"errors" => %{"time_zone" => ["is not a known time zone"]}} = error
    end
  end

  describe "GET and PATCH /api/v1/account/settings" do
    test "members can read settings but need account:manage to update", %{conn: conn} = ctx do
      member_token = token(ctx, scopes: ["api:read", "api:write"])

      body =
        conn |> api(member_token, ctx) |> get("/api/v1/account/settings") |> json_response(200)

      assert body["data"] == %{"time_zone" => "Etc/UTC"}

      OpenApiSpex.TestAssertions.assert_schema(
        body,
        "AccountSettingsResponse",
        GoodBaseWeb.ApiSpec.spec()
      )

      assert conn
             |> api(member_token, ctx)
             |> patch("/api/v1/account/settings", %{time_zone: "America/Chicago"})
             |> json_response(403)
    end

    test "admins can update the account time zone and invalid values return 422", %{conn: conn} do
      admin = user_fixture()
      account = account_fixture(%{name: "Admin Corp"})
      account_user_fixture(admin, account, :admin)
      ctx = %{user: admin, account: account}
      admin_token = token(ctx, scopes: ["api:read", "api:write"])

      updated =
        conn
        |> api(admin_token, ctx)
        |> patch("/api/v1/account/settings", %{time_zone: "America/Chicago"})
        |> json_response(200)

      assert updated["data"] == %{"time_zone" => "America/Chicago"}
      assert Accounts.get_account(account.id).time_zone == "America/Chicago"

      prefs =
        conn
        |> api(admin_token, ctx)
        |> get("/api/v1/me/preferences")
        |> json_response(200)

      assert prefs["data"] == %{
               "time_zone" => nil,
               "effective_time_zone" => "America/Chicago"
             }

      error =
        conn
        |> api(admin_token, ctx)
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
            "access :index, scope: :read, superadmin: true, service_account: true",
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

      assert spec["paths"]["/api/v1/me"]["get"]["x-access"] ==
               %{"scope" => "api:read", "service_account" => true}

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

    test "lets a browser send the Idempotency-Key an operation declares", %{conn: conn} do
      conn =
        conn
        |> put_req_header("origin", "http://allowed.test")
        |> put_req_header("access-control-request-method", "POST")
        |> put_req_header("access-control-request-headers", "authorization,idempotency-key")
        |> options("/api/v1/me")

      assert [headers] = get_resp_header(conn, "access-control-allow-headers")
      assert "idempotency-key" in (headers |> String.downcase() |> String.split(","))
    end

    test "adds the header to a real response, for an allowed origin only", %{conn: conn} = ctx do
      token = token(ctx)

      allowed =
        conn
        |> api(token, ctx)
        |> put_req_header("origin", "http://allowed.test")
        |> get("/api/v1/me")

      other =
        conn
        |> api(token, ctx)
        |> put_req_header("origin", "http://evil.test")
        |> get("/api/v1/me")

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
