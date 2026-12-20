defmodule GoodBaseWeb.UserApiRouterTest do
  # Not async: the router is named in application config, which is global.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBaseWeb.ApiSpec
  alias OpenApiSpex.Plug.Cache

  setup do
    previous = Application.fetch_env(:goodbase_web, :api_router)
    Application.put_env(:goodbase_web, :api_router, UserAppWeb.ApiRouter)
    erase_cached_spec()

    on_exit(fn ->
      case previous do
        {:ok, router} -> Application.put_env(:goodbase_web, :api_router, router)
        :error -> Application.delete_env(:goodbase_web, :api_router)
      end

      erase_cached_spec()
    end)

    account = account_fixture(%{name: "Acme Corp"})
    user = user_fixture()
    account_user_fixture(user, account, :member)
    admin = user_fixture()
    account_user_fixture(admin, account, :admin)
    %{account: account, user: user, admin: admin}
  end

  # `PutApiSpec` caches the spec on first use, so a test that changes the
  # router must clear it.
  defp erase_cached_spec, do: Cache.adapter().erase(ApiSpec)

  # `{token, account slug}` of a signed-in member.
  defp token(ctx, scopes \\ ["api:read"], user \\ nil) do
    {oauth_access_token_fixture(user || ctx.user, scopes: scopes), ctx.account.slug}
  end

  def authorize(_, "members:view", _), do: :deny
  def authorize(_, _, _), do: :continue

  test "a policy veto blocks an otherwise granted API action", %{conn: conn} = ctx do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_authorization_policies, policy: __MODULE__)
    assert conn |> api(token(ctx)) |> get("/api/v1/widgets") |> json_response(403)
  end

  @forbidden %{"errors" => %{"detail" => "Forbidden - insufficient permissions"}}

  defp api(conn, {token, slug}),
    do: conn |> api(token) |> put_req_header("x-goodbase-account", slug)

  defp api(conn, token) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
  end

  defp served_spec(conn), do: conn |> get("/api/v1/openapi") |> json_response(200)

  describe "a read route added through the extension point" do
    test "answers with the selected account, matching its schema", %{conn: conn} = ctx do
      body = conn |> api(token(ctx)) |> get("/api/v1/widgets") |> json_response(200)

      assert [%{"account_id" => account_id}] = body["data"]
      assert account_id == ctx.account.id

      OpenApiSpex.TestAssertions.assert_schema(
        body,
        "WidgetListResponse",
        ApiSpec.spec()
      )
    end

    test "requires a credential", %{conn: conn} do
      unauthorized = %{"errors" => %{"detail" => "Unauthorized - valid credential required"}}

      assert conn
             |> put_req_header("accept", "application/json")
             |> get("/api/v1/widgets")
             |> json_response(401) == unauthorized

      assert conn |> api("pk_nope") |> get("/api/v1/widgets") |> json_response(401) ==
               unauthorized
    end
  end

  describe "a write route added through the extension point" do
    test "rejects a token without api:write, naming the scope", %{conn: conn} = ctx do
      conn =
        conn
        |> api(token(ctx, ["api:read"], ctx.admin))
        |> post("/api/v1/widgets", %{name: "Gear"})

      assert json_response(conn, 403) == @forbidden

      assert get_resp_header(conn, "www-authenticate") ==
               [~s|Bearer error="insufficient_scope", scope="api:write"|]
    end

    test "rejects a write token whose member lacks the action's permission",
         %{conn: conn} = ctx do
      conn = conn |> api(token(ctx, ["api:write"])) |> post("/api/v1/widgets", %{name: "Gear"})

      assert json_response(conn, 403) == @forbidden
      assert get_resp_header(conn, "www-authenticate") == []
    end

    test "accepts a write token whose member holds the permission", %{conn: conn} = ctx do
      body =
        conn
        |> api(token(ctx, ["api:write"], ctx.admin))
        |> post("/api/v1/widgets", %{name: "Gear"})
        |> json_response(201)

      assert body["data"] == %{"name" => "Gear", "account_id" => ctx.account.id}
      OpenApiSpex.TestAssertions.assert_schema(body, "WidgetResponse", ApiSpec.spec())
    end

    test "write does not imply read", %{conn: conn} = ctx do
      conn = conn |> api(token(ctx, ["api:write"], ctx.admin)) |> get("/api/v1/widgets")

      assert json_response(conn, 403) == @forbidden
    end

    test "a member who loses the permission is refused on the next request",
         %{conn: conn} = ctx do
      token = token(ctx, ["api:write"], ctx.admin)
      GoodBase.Repo.delete_all(GoodBase.Authorization.AccountUserRole)

      conn = conn |> api(token) |> post("/api/v1/widgets", %{name: "Gear"})
      assert json_response(conn, 403) == @forbidden
    end

    test "renders its errors through the fallback controller", %{conn: conn} = ctx do
      conn = conn |> api(token(ctx, ["api:write"], ctx.admin)) |> post("/api/v1/widgets", %{})

      assert json_response(conn, 422) == %{"errors" => %{"name" => ["can't be blank"]}}
    end
  end

  describe "startup check" do
    test "passes the reference user router" do
      assert GoodBaseWeb.ApiAccess.validate_routes() == :ok
    end
  end

  describe "CORS" do
    test "answers a preflight for a user route", %{conn: conn} do
      conn =
        conn
        |> put_req_header("origin", "http://allowed.test")
        |> put_req_header("access-control-request-method", "POST")
        |> put_req_header("access-control-request-headers", "authorization")
        |> options("/api/v1/widgets")

      assert conn.status == 204
      assert get_resp_header(conn, "access-control-allow-origin") == ["http://allowed.test"]
    end

    test "adds the header to a user route's response", %{conn: conn} = ctx do
      conn =
        conn
        |> api(token(ctx))
        |> put_req_header("origin", "http://allowed.test")
        |> get("/api/v1/widgets")

      assert conn.status == 200
      assert get_resp_header(conn, "access-control-allow-origin") == ["http://allowed.test"]
    end
  end

  describe "routing" do
    test "an upstream route wins over a user route with the same verb and path",
         %{conn: conn} = ctx do
      body = conn |> api(token(ctx)) |> get("/api/v1/me") |> json_response(200)

      assert body["data"]["account"]["id"] == ctx.account.id
      assert Map.has_key?(body["data"], "permissions")
    end

    test "an unknown API path still answers 404 in JSON", %{conn: conn} do
      conn = conn |> put_req_header("accept", "application/json") |> get("/api/v1/nope")
      assert json_response(conn, 404) == %{"errors" => %{"detail" => "Not Found"}}
    end

    test "a user route outside /api/v1 is not mounted", %{conn: conn} do
      conn = conn |> put_req_header("accept", "application/json") |> get("/elsewhere/widgets")
      assert json_response(conn, 404) == %{"errors" => %{"detail" => "Not Found"}}
    end
  end

  describe "the served spec" do
    test "lists the user routes beside upstream's, with their schemas", %{conn: conn} do
      spec = served_spec(conn)

      assert %{"get" => %{"operationId" => _}, "post" => %{"operationId" => _}} =
               spec["paths"]["/api/v1/widgets"]

      assert spec["paths"]["/api/v1/me"]["get"]["operationId"] =~ "MeController"
      assert spec["paths"]["/api/v1/widgets"]["post"]["requestBody"]

      assert spec["paths"]["/api/v1/widgets"]["get"]["x-access"] ==
               %{
                 "scope" => "api:read",
                 "permission" => "members:view",
                 "service_account" => true
               }

      assert spec["paths"]["/api/v1/widgets"]["post"]["x-access"] ==
               %{
                 "scope" => "api:write",
                 "permission" => "members:invite",
                 "service_account" => true
               }

      for name <- ~w(Widget WidgetParams WidgetResponse WidgetListResponse MeResponse) do
        assert Map.has_key?(spec["components"]["schemas"], name), "missing schema #{name}"
      end
    end

    test "leaves out user routes that can never run", %{conn: conn} do
      spec = served_spec(conn)

      refute Map.has_key?(spec["paths"], "/elsewhere/widgets")
      refute spec["paths"]["/api/v1/me"]["get"]["operationId"] =~ "WidgetController"
    end

    test "is the document ApiSpec.spec/0 builds, which `just cli spec` writes", %{conn: conn} do
      expected =
        ApiSpec.spec()
        |> OpenApiSpex.OpenApi.to_map()
        |> Jason.encode!()
        |> Jason.decode!()

      assert served_spec(conn) == expected
    end
  end

  describe "without a user router" do
    setup do
      Application.delete_env(:goodbase_web, :api_router)
      erase_cached_spec()
    end

    test "the forward answers 404 and the spec lists upstream routes only", %{conn: conn} = ctx do
      conn1 = conn |> api(token(ctx)) |> get("/api/v1/widgets")
      assert json_response(conn1, 404) == %{"errors" => %{"detail" => "Not Found"}}

      spec = served_spec(conn)
      refute Map.has_key?(spec["paths"], "/api/v1/widgets")
      assert Map.has_key?(spec["paths"], "/api/v1/me")
    end
  end
end
