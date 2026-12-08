defmodule GoodBaseWeb.ApiTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts
  alias GoodBaseWeb.Plugs.ApiAuth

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

      assert body["data"]["user"] == %{"id" => ctx.user.id, "email" => ctx.user.email}

      assert body["data"]["account"] == %{
               "id" => ctx.account.id,
               "name" => "Acme Corp",
               "slug" => ctx.account.slug
             }

      assert %{"name" => "Key", "type" => "public"} = body["data"]["api_key"]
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

    test "403 when the member's roles lack api_keys:manage", %{conn: conn} do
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
  end

  describe "ApiAuth :require_write_access" do
    defp authed(conn, token) do
      conn
      |> api(token)
      |> Phoenix.Controller.put_format("json")
      |> ApiAuth.call(ApiAuth.init(:require_api_auth))
    end

    test "passes a private key", %{conn: conn} = ctx do
      conn =
        conn
        |> authed(token(ctx, %{type: :private}))
        |> ApiAuth.call(ApiAuth.init(:require_write_access))

      refute conn.halted
    end

    test "403 for a public key", %{conn: conn} = ctx do
      conn = conn |> authed(token(ctx)) |> ApiAuth.call(ApiAuth.init(:require_write_access))

      assert conn.halted

      assert json_response(conn, 403) == %{
               "errors" => %{"detail" => "Forbidden - insufficient permissions"}
             }
    end

    test "403 when nothing authenticated first", %{conn: conn} do
      conn =
        conn
        |> Phoenix.Controller.put_format("json")
        |> ApiAuth.call(ApiAuth.init(:require_write_access))

      assert conn.halted
      assert conn.status == 403
    end
  end

  describe "documentation" do
    test "GET /api/v1/openapi serves the spec without a key", %{conn: conn} do
      spec = conn |> get("/api/v1/openapi") |> json_response(200)

      assert spec["openapi"] =~ "3."
      assert spec["components"]["securitySchemes"]["bearerAuth"]["scheme"] == "bearer"
      assert spec["security"] == [%{"bearerAuth" => []}]
      assert %{"get" => %{"operationId" => _}} = spec["paths"]["/api/v1/me"]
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
