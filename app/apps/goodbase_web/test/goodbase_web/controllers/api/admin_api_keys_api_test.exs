defmodule GoodBaseWeb.AdminApiKeysApiTest do
  use GoodBaseWeb.ConnCase, async: false

  import Ecto.Query
  import GoodBase.AccountsFixtures

  alias GoodBase.{Accounts, Audit, Repo}
  alias GoodBase.Accounts.Scope
  alias GoodBaseWeb.ApiSpec

  setup do
    previous_router = Application.get_env(:goodbase_web, :api_router)
    previous_audit = Application.get_env(:goodbase, Audit)
    previous_cors = Application.get_env(:goodbase_web, :cors_origins)
    Application.put_env(:goodbase_web, :api_router, UserAppWeb.SuperadminApiRouter)
    Application.put_env(:goodbase_web, :cors_origins, ["https://console.example.com"])

    on_exit(fn ->
      restore_env(:goodbase_web, :api_router, previous_router)
      restore_env(:goodbase, Audit, previous_audit)
      restore_env(:goodbase_web, :cors_origins, previous_cors)
    end)

    # Superadmin belongs to neither account.
    superadmin = superadmin_fixture()
    superadmin_scope = Scope.for_user(superadmin)
    alpha = account_fixture(%{name: "Alpha Co"})
    beta = account_fixture(%{name: "Beta Co"})

    %{
      superadmin: superadmin,
      superadmin_scope: superadmin_scope,
      alpha: alpha,
      beta: beta
    }
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, val), do: Application.put_env(app, key, val)

  defp enable_audit do
    Application.put_env(:goodbase, Audit,
      api_key: "ga_test_key",
      base_url: "https://goodaudit.test",
      req_options: [plug: fn conn -> Plug.Conn.send_resp(conn, 200, "{}") end]
    )
  end

  defp audit_entries(action) do
    Repo.all(
      from(r in "runs",
        prefix: "pgflow",
        where: r.flow_slug == "audit_deliver",
        order_by: r.started_at,
        select: r.input
      )
    )
    |> Enum.map(& &1["entry"])
    |> Enum.filter(&(&1["action"] == action))
  end

  defp api(conn, token, account_slug \\ nil) do
    conn =
      conn
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)

    if account_slug, do: put_req_header(conn, "x-goodbase-account", account_slug), else: conn
  end

  describe "installation-only admin API keys" do
    test "work on superadmin: true endpoints without account membership and enforce scopes", %{
      conn: conn,
      superadmin_scope: scope,
      alpha: alpha
    } do
      {:ok, {_read_key, read_token}} =
        Accounts.create_admin_key(scope, %{name: "Read", scopes: ["api:read"]})

      {:ok, {_write_key, write_token}} =
        Accounts.create_admin_key(scope, %{name: "Write", scopes: ["api:write"]})

      assert conn |> api(read_token) |> get("/api/v1/admin/check") |> json_response(200) == %{
               "ok" => true
             }

      denied = conn |> api(read_token) |> post("/api/v1/admin/check", %{})
      assert json_response(denied, 403)

      assert get_resp_header(denied, "www-authenticate") ==
               [~s|Bearer error="insufficient_scope", scope="api:write"|]

      assert conn |> api(write_token) |> post("/api/v1/admin/check", %{}) |> json_response(200) ==
               %{"created" => true}

      denied_read = conn |> api(write_token) |> get("/api/v1/admin/check")
      assert json_response(denied_read, 403)

      assert get_resp_header(denied_read, "www-authenticate") ==
               [~s|Bearer error="insufficient_scope", scope="api:read"|]

      # Rejects X-Goodbase-Account on installation-wide endpoints.
      bad = conn |> api(read_token, alpha.slug) |> get("/api/v1/admin/check")
      assert json_response(bad, 400)["errors"]["detail"] =~ "X-Goodbase-Account"

      # Refused on account endpoints (both /me, /accounts and opted-in cross_account routes).
      assert conn |> api(read_token) |> get("/api/v1/accounts") |> json_response(403)
      assert conn |> api(read_token) |> get("/api/v1/me") |> json_response(403)
      assert conn |> api(read_token, alpha.slug) |> get("/api/v1/me") |> json_response(403)

      assert conn
             |> api(read_token, alpha.slug)
             |> get("/api/v1/account/settings")
             |> json_response(403)

      assert conn |> api(read_token, alpha.slug) |> get("/api/v1/files") |> json_response(403)
    end

    test "stop working on revocation, expiration, and demotion (even after re-promotion)", %{
      conn: conn,
      superadmin: superadmin,
      superadmin_scope: scope
    } do
      {:ok, {revoked_key, revoked_token}} =
        Accounts.create_admin_key(scope, %{name: "Revoke me", scopes: ["api:read"]})

      {:ok, _} = Accounts.revoke_admin_key(scope, revoked_key.id)
      assert conn |> api(revoked_token) |> get("/api/v1/admin/check") |> json_response(401)

      {:ok, {expiring_key, expired_token}} =
        Accounts.create_admin_key(scope, %{name: "Expire me", scopes: ["api:read"]})

      Repo.update!(
        Ecto.Changeset.change(expiring_key,
          expires_at: DateTime.add(DateTime.utc_now(), -10, :second)
        )
      )

      assert conn |> api(expired_token) |> get("/api/v1/admin/check") |> json_response(401)

      {:ok, {_demote_key, demote_token}} =
        Accounts.create_admin_key(scope, %{name: "Demote me", scopes: ["api:read"]})

      {:ok, demoted} = Accounts.set_superadmin(superadmin, false)
      assert conn |> api(demote_token) |> get("/api/v1/admin/check") |> json_response(401)

      {:ok, _repromoted} = Accounts.set_superadmin(demoted, true)
      assert conn |> api(demote_token) |> get("/api/v1/admin/check") |> json_response(401)
    end
  end

  describe "cross-account admin API keys across two accounts" do
    test "reads and writes selected account settings and files while isolating the other account",
         %{
           conn: conn,
           superadmin: superadmin,
           superadmin_scope: scope,
           alpha: alpha,
           beta: beta
         } do
      enable_audit()

      {:ok, {key, token}} =
        Accounts.create_admin_key(scope, %{
          name: "Cross Ops",
          scopes: ["api:read", "api:write"],
          cross_account: true
        })

      # Account settings: update Alpha, verify Beta stays untouched.
      assert %{
               "data" => %{"time_zone" => "America/New_York"}
             } =
               conn
               |> api(token, alpha.slug)
               |> patch("/api/v1/account/settings", %{"time_zone" => "America/New_York"})
               |> json_response(200)

      assert %{"data" => %{"time_zone" => "America/New_York"}} =
               conn
               |> api(token, alpha.slug)
               |> get("/api/v1/account/settings")
               |> json_response(200)

      assert %{"data" => %{"time_zone" => "Etc/UTC"}} =
               conn
               |> api(token, beta.slug)
               |> get("/api/v1/account/settings")
               |> json_response(200)

      # Files: upload into Alpha, read/url from Alpha, reject ID from Beta, delete from Alpha.
      created =
        conn
        |> api(token, alpha.slug)
        |> post("/api/v1/files", %{
          "filename" => "alpha-doc.txt",
          "content_base64" => Base.encode64("hello alpha")
        })
        |> json_response(201)

      file_id = created["data"]["id"]
      assert created["data"]["filename"] == "alpha-doc.txt"

      alpha_list =
        conn |> api(token, alpha.slug) |> get("/api/v1/files") |> json_response(200)

      assert Enum.map(alpha_list["data"], & &1["id"]) == [file_id]

      beta_list =
        conn |> api(token, beta.slug) |> get("/api/v1/files") |> json_response(200)

      assert beta_list["data"] == []

      # Cross-tenant isolation: Alpha's file ID is 404 when targeting Beta.
      assert conn
             |> api(token, beta.slug)
             |> get("/api/v1/files/#{file_id}")
             |> json_response(404)

      assert conn
             |> api(token, beta.slug)
             |> get("/api/v1/files/#{file_id}/url")
             |> json_response(404)

      assert conn
             |> api(token, beta.slug)
             |> delete("/api/v1/files/#{file_id}")
             |> json_response(404)

      # Still accessible and deletable when targeting Alpha.
      assert %{"data" => %{"url" => url}} =
               conn
               |> api(token, alpha.slug)
               |> get("/api/v1/files/#{file_id}/url")
               |> json_response(200)

      assert is_binary(url)

      assert conn
             |> api(token, alpha.slug)
             |> delete("/api/v1/files/#{file_id}")
             |> response(204)

      assert conn
             |> api(token, alpha.slug)
             |> get("/api/v1/files/#{file_id}")
             |> json_response(404)

      # Audit records name issuer, key, and target account without exposing token.
      assert [settings_audit] = audit_entries("account.settings_updated")
      assert settings_audit["actor_id"] == superadmin.id
      assert settings_audit["external_tenant_id"] == alpha.id

      assert settings_audit["metadata"]["admin_api_key"] == %{
               "api_key_id" => key.id,
               "issuer_user_id" => superadmin.id,
               "target_account_id" => alpha.id,
               "cross_account" => true
             }

      refute Jason.encode!(settings_audit) =~ token

      # Unsupported endpoints (/me, /me/preferences) remain 403 even with cross_account + header.
      assert conn |> api(token, alpha.slug) |> get("/api/v1/me") |> json_response(403)
      assert conn |> api(token, alpha.slug) |> get("/api/v1/me/preferences") |> json_response(403)
    end

    test "enforces scopes, header validation, and inactive account checks", %{
      conn: conn,
      superadmin_scope: scope,
      alpha: alpha
    } do
      {:ok, {_read_key, read_token}} =
        Accounts.create_admin_key(scope, %{
          name: "Cross Read Only",
          scopes: ["api:read"],
          cross_account: true
        })

      # Read succeeds, write fails with insufficient_scope.
      assert conn
             |> api(read_token, alpha.slug)
             |> get("/api/v1/account/settings")
             |> json_response(200)

      denied =
        conn
        |> api(read_token, alpha.slug)
        |> patch("/api/v1/account/settings", %{"time_zone" => "America/Chicago"})

      assert json_response(denied, 403)

      assert get_resp_header(denied, "www-authenticate") ==
               [~s|Bearer error="insufficient_scope", scope="api:write"|]

      # Missing header -> 400.
      assert json_response(
               conn |> api(read_token) |> get("/api/v1/account/settings"),
               400
             )["errors"]["detail"] =~ "Missing"

      # Malformed headers -> 400.
      for bad_slug <- ["", "BAD_SLUG", "alpha,beta", "../etc"] do
        assert json_response(
                 conn |> api(read_token, bad_slug) |> get("/api/v1/account/settings"),
                 400
               )["errors"]["detail"] =~ "Invalid"
      end

      # Duplicate header -> 400.
      dup_conn =
        conn
        |> api(read_token)
        |> Map.update!(:req_headers, fn headers ->
          headers ++
            [{"x-goodbase-account", alpha.slug}, {"x-goodbase-account", "other-slug"}]
        end)
        |> get("/api/v1/account/settings")

      assert json_response(dup_conn, 400)["errors"]["detail"] =~ "Duplicate"

      # Unknown account -> 404.
      assert conn
             |> api(read_token, "does-not-exist")
             |> get("/api/v1/account/settings")
             |> json_response(404)

      # Suspended account -> 404.
      suspended = account_fixture(%{name: "Suspended Co"})
      Repo.update!(Ecto.Changeset.change(suspended, status: :suspended))

      assert conn
             |> api(read_token, suspended.slug)
             |> get("/api/v1/account/settings")
             |> json_response(404)
    end

    test "a service account cannot send X-Goodbase-Account, and a refused request is not recorded as use",
         %{conn: conn, alpha: alpha, beta: beta} do
      {credential, token} =
        service_account_credential_fixture(alpha, permissions: ["files:view"])

      for slug <- [beta.slug, alpha.slug] do
        body = conn |> api(token, slug) |> get("/api/v1/files") |> json_response(400)
        assert body["errors"]["detail"] =~ "not allowed with service account"
      end

      assert Repo.reload!(credential).last_used_at == nil

      assert conn |> api(token) |> get("/api/v1/files") |> json_response(200)
      assert %DateTime{} = Repo.reload!(credential).last_used_at
    end

    test "CORS preflight allows X-Goodbase-Account and OpenAPI documents cross_account opt-in", %{
      conn: conn
    } do
      preflight =
        conn
        |> put_req_header("origin", "https://console.example.com")
        |> put_req_header("access-control-request-method", "GET")
        |> put_req_header("access-control-request-headers", "Authorization, X-Goodbase-Account")
        |> options("/api/v1/account/settings")

      assert preflight.status == 204

      assert get_resp_header(preflight, "access-control-allow-origin") == [
               "https://console.example.com"
             ]

      stale_origin =
        conn
        |> put_req_header("origin", "http://allowed.test")
        |> put_req_header("access-control-request-method", "GET")
        |> options("/api/v1/account/settings")

      assert get_resp_header(stale_origin, "access-control-allow-origin") == []

      allowed_headers =
        preflight
        |> get_resp_header("access-control-allow-headers")
        |> Enum.join(",")
        |> String.downcase()

      assert allowed_headers =~ "x-goodbase-account"

      spec = ApiSpec.spec()
      settings_get = spec.paths["/api/v1/account/settings"].get
      assert settings_get.extensions["x-access"]["cross_account"] == true

      assert Enum.any?(settings_get.parameters, fn p ->
               p.in == :header and to_string(p.name) == "X-Goodbase-Account"
             end)

      me_get = spec.paths["/api/v1/me"].get
      refute Map.has_key?(me_get.extensions["x-access"], "cross_account")

      assert Enum.any?(me_get.parameters || [], fn p ->
               p.in == :header and String.downcase(to_string(p.name)) == "x-goodbase-account"
             end)

      accounts_get = spec.paths["/api/v1/accounts"].get
      assert accounts_get.extensions["x-access"]["user_scoped"] == true

      refute Enum.any?(accounts_get.parameters || [], fn p ->
               p.in == :header and String.downcase(to_string(p.name)) == "x-goodbase-account"
             end)
    end
  end
end
