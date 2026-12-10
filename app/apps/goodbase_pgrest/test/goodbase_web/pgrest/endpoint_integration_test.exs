defmodule GoodBase.PgRestWeb.EndpointIntegrationTest do
  use GoodBase.PgRest.Case

  alias GoodBase.{Accounts, RateLimit, Repo}
  alias GoodBase.PgRest.{TestProject, TestPublicItem, TestTask}

  setup do
    enable_pgrest!(
      introspect: [only: ["gb_rest_test_introspected"]],
      function_permissions: %{
        {"public", "gb_rest_test_introspected"} => [scope: :read, permission: "pgrest_test:view"]
      }
    )

    :ok
  end

  defp auth_conn(conn, token) do
    put_req_header(conn, "authorization", "Bearer " <> token)
  end

  describe "authentication and PostgREST error shapes" do
    test "missing Authorization header returns 401 PGRST302 with Proxy-Status", %{conn: conn} do
      conn = get(conn, "/rest/v1/gb_rest_test_projects")

      assert conn.status == 401
      assert get_resp_header(conn, "proxy-status") == ["PostgREST; error=PGRST302"]
      assert get_resp_header(conn, "www-authenticate") == ["Bearer"]

      body = json_response(conn, 401)
      assert body["code"] == "PGRST302"
      assert Map.has_key?(body, "details")
      assert Map.has_key?(body, "hint")
      assert is_binary(body["message"])
    end

    test "invalid and revoked API keys return 401 PGRST301", %{conn: conn} do
      bad =
        conn
        |> auth_conn("sk_not_a_real_key")
        |> get("/rest/v1/gb_rest_test_projects")

      assert bad.status == 401
      assert get_resp_header(bad, "proxy-status") == ["PostgREST; error=PGRST301"]
      assert json_response(bad, 401)["code"] == "PGRST301"

      %{api_key: api_key, token: token} = api_key_fixture()
      {:ok, _revoked} = Accounts.revoke_api_key(api_key)

      revoked =
        build_conn()
        |> auth_conn(token)
        |> get("/rest/v1/gb_rest_test_projects")

      assert revoked.status == 401
      assert json_response(revoked, 401)["code"] == "PGRST301"
    end

    test "member without api_keys:use gets 403 42501", %{conn: conn} do
      %{token: token} = api_key_fixture(permissions: ["pgrest_test:view"])

      conn =
        conn
        |> auth_conn(token)
        |> get("/rest/v1/gb_rest_test_projects")

      assert conn.status == 403
      assert get_resp_header(conn, "proxy-status") == ["PostgREST; error=42501"]
      assert json_response(conn, 403)["code"] == "42501"
    end

    test "authenticated member lacking resource permission gets 403 (not 401) 42501", %{
      conn: conn
    } do
      %{account: account, token: token} =
        api_key_fixture(permissions: ["api_keys:use", "pgrest_test:view"])

      project = Repo.insert!(%TestProject{name: "Protected", account_id: account.id})

      conn =
        conn
        |> auth_conn(token)
        |> delete("/rest/v1/gb_rest_test_projects?id=eq.#{project.id}")

      assert conn.status == 403
      assert get_resp_header(conn, "proxy-status") == ["PostgREST; error=42501"]
      assert json_response(conn, 403)["code"] == "42501"
    end
  end

  describe "API key scopes (write does not imply read)" do
    test "read-only key can GET and embed, but cannot POST", %{conn: conn} do
      %{account: account, token: read_token} = api_key_fixture(scopes: ["api:read"])
      project = Repo.insert!(%TestProject{name: "Alpha", account_id: account.id})
      Repo.insert!(%TestTask{title: "First", project_id: project.id, account_id: account.id})

      ok =
        conn
        |> auth_conn(read_token)
        |> get("/rest/v1/gb_rest_test_projects?select=id,name,tasks(title)")

      assert [%{"name" => "Alpha", "tasks" => [%{"title" => "First"}]}] = json_response(ok, 200)

      denied =
        build_conn()
        |> auth_conn(read_token)
        |> put_req_header("content-type", "application/json")
        |> post("/rest/v1/gb_rest_test_projects", Jason.encode!(%{name: "Nope"}))

      assert denied.status == 403
      assert json_response(denied, 403)["code"] == "42501"
    end

    test "write-only key can POST with return=minimal, but cannot GET or POST return=representation",
         %{conn: conn} do
      %{token: write_token} = api_key_fixture(scopes: ["api:write"])

      created =
        conn
        |> auth_conn(write_token)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("prefer", "return=minimal")
        |> post("/rest/v1/gb_rest_test_projects", Jason.encode!(%{name: "Write Only"}))

      assert created.status == 201

      read_denied =
        build_conn()
        |> auth_conn(write_token)
        |> get("/rest/v1/gb_rest_test_projects")

      assert read_denied.status == 403
      assert json_response(read_denied, 403)["code"] == "42501"

      repr_denied =
        build_conn()
        |> auth_conn(write_token)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("prefer", "return=representation")
        |> post("/rest/v1/gb_rest_test_projects", Jason.encode!(%{name: "Needs Read"}))

      assert repr_denied.status == 403
      assert json_response(repr_denied, 403)["code"] == "42501"
    end
  end

  describe "account isolation, custom scope composition, and anti-spoofing" do
    test "Account A cannot see Account B rows via GET, embeds, or counts, and soft-delete scope composes",
         %{conn: conn} do
      %{account: account_a, token: token_a} = api_key_fixture()
      %{account: account_b} = api_key_fixture()

      proj_a = Repo.insert!(%TestProject{name: "Proj A", account_id: account_a.id})
      proj_b = Repo.insert!(%TestProject{name: "Proj B", account_id: account_b.id})

      Repo.insert!(%TestTask{title: "Visible A", project_id: proj_a.id, account_id: account_a.id})

      Repo.insert!(%TestTask{
        title: "Deleted A",
        project_id: proj_a.id,
        account_id: account_a.id,
        deleted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

      Repo.insert!(%TestTask{title: "Secret B", project_id: proj_b.id, account_id: account_b.id})

      resp =
        conn
        |> auth_conn(token_a)
        |> put_req_header("prefer", "count=exact")
        |> get("/rest/v1/gb_rest_test_tasks?select=title,project:gb_rest_test_projects(name)")

      assert resp.status == 200
      assert get_resp_header(resp, "content-range") == ["0-0/1"]

      assert [%{"title" => "Visible A", "project" => %{"name" => "Proj A"}}] =
               json_response(resp, 200)
    end

    test "POST injects caller account_id for default and custom changesets, and rejects spoofed account_id",
         %{conn: conn} do
      %{account: account_a, token: token_a} = api_key_fixture()
      %{account: account_b} = api_key_fixture()

      spoofed =
        conn
        |> auth_conn(token_a)
        |> put_req_header("content-type", "application/json")
        |> post(
          "/rest/v1/gb_rest_test_projects",
          Jason.encode!(%{name: "Spoof", account_id: account_b.id})
        )

      assert spoofed.status == 403
      assert json_response(spoofed, 403)["code"] == "42501"

      proj_resp =
        build_conn()
        |> auth_conn(token_a)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("prefer", "return=representation")
        |> post("/rest/v1/gb_rest_test_projects", Jason.encode!(%{name: "Own Project"}))

      assert [%{"id" => proj_id, "account_id" => returned_account_id}] =
               json_response(proj_resp, 201)

      assert returned_account_id == account_a.id

      task_resp =
        build_conn()
        |> auth_conn(token_a)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("prefer", "return=representation")
        |> post(
          "/rest/v1/gb_rest_test_tasks",
          Jason.encode!(%{title: "Own Task", project_id: proj_id})
        )

      assert [%{"title" => "Own Task", "account_id" => task_account_id}] =
               json_response(task_resp, 201)

      assert task_account_id == account_a.id
    end

    test "PATCH and DELETE cannot mutate or delete another account's row, and PATCH rejects account_id",
         %{conn: conn} do
      %{account: account_a, token: token_a} = api_key_fixture()
      %{account: account_b} = api_key_fixture()

      task_a = Repo.insert!(%TestTask{title: "A Task", account_id: account_a.id})
      task_b = Repo.insert!(%TestTask{title: "B Task", account_id: account_b.id})

      cross_patch =
        conn
        |> auth_conn(token_a)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("prefer", "return=representation")
        |> patch(
          "/rest/v1/gb_rest_test_tasks?id=eq.#{task_b.id}",
          Jason.encode!(%{title: "Hacked"})
        )

      assert json_response(cross_patch, 200) == []
      assert Repo.get!(TestTask, task_b.id).title == "B Task"

      spoof_patch =
        build_conn()
        |> auth_conn(token_a)
        |> put_req_header("content-type", "application/json")
        |> patch(
          "/rest/v1/gb_rest_test_tasks?id=eq.#{task_a.id}",
          Jason.encode!(%{account_id: account_b.id})
        )

      assert spoof_patch.status == 403
      assert json_response(spoof_patch, 403)["code"] == "42501"
      assert Repo.get!(TestTask, task_a.id).account_id == account_a.id

      cross_delete =
        build_conn()
        |> auth_conn(token_a)
        |> delete("/rest/v1/gb_rest_test_tasks?id=eq.#{task_b.id}")

      assert cross_delete.status == 204
      assert Repo.get!(TestTask, task_b.id).title == "B Task"
    end

    test "PUT and merge-duplicates upsert isolate accounts and fail closed on cross-account conflict",
         %{conn: conn} do
      %{account: account_a, token: token_a} = api_key_fixture()
      %{account: account_b} = api_key_fixture()

      proj_a = Repo.insert!(%TestProject{name: "A Original", account_id: account_a.id})
      proj_b = Repo.insert!(%TestProject{name: "B Original", account_id: account_b.id})

      own_put =
        conn
        |> auth_conn(token_a)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("prefer", "return=representation")
        |> put(
          "/rest/v1/gb_rest_test_projects?id=eq.#{proj_a.id}",
          Jason.encode!(%{id: proj_a.id, name: "A Updated"})
        )

      assert [%{"name" => "A Updated", "account_id" => returned_account_id}] =
               json_response(own_put, 200)

      assert returned_account_id == account_a.id

      cross_put =
        build_conn()
        |> auth_conn(token_a)
        |> put_req_header("content-type", "application/json")
        |> put(
          "/rest/v1/gb_rest_test_projects?id=eq.#{proj_b.id}",
          Jason.encode!(%{id: proj_b.id, name: "Hijacked"})
        )

      assert cross_put.status == 403
      assert json_response(cross_put, 403)["code"] == "42501"
      assert Repo.get!(TestProject, proj_b.id).name == "B Original"

      cross_merge =
        build_conn()
        |> auth_conn(token_a)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("prefer", "resolution=merge-duplicates")
        |> post(
          "/rest/v1/gb_rest_test_projects",
          Jason.encode!(%{id: proj_b.id, name: "Hijacked Merge"})
        )

      assert cross_merge.status == 403
      assert json_response(cross_merge, 403)["code"] == "42501"
      assert Repo.get!(TestProject, proj_b.id).name == "B Original"
    end

    test "POST with ?columns= fails closed on account-scoped resources", %{conn: conn} do
      %{token: token_a} = api_key_fixture()

      resp =
        conn
        |> auth_conn(token_a)
        |> put_req_header("content-type", "application/json")
        |> post(
          "/rest/v1/gb_rest_test_projects?columns=name",
          Jason.encode!(%{name: "Columns Param"})
        )

      assert resp.status in [400, 403]
      assert Repo.aggregate(TestProject, :count) == 0
    end

    test "account_scoped: false resource with permission: nil allows any api_keys:use member to read only",
         %{conn: conn} do
      Repo.insert!(%TestPublicItem{label: "Shared"})
      %{token: token} = api_key_fixture(permissions: ["api_keys:use"])

      ok =
        conn
        |> auth_conn(token)
        |> get("/rest/v1/gb_rest_test_public_items?select=label")

      assert [%{"label" => "Shared"}] = json_response(ok, 200)

      denied =
        build_conn()
        |> auth_conn(token)
        |> put_req_header("content-type", "application/json")
        |> post("/rest/v1/gb_rest_test_public_items", Jason.encode!(%{label: "No"}))

      assert denied.status == 403
      assert json_response(denied, 403)["code"] == "42501"
    end
  end

  describe "CORS and OPTIONS" do
    test "preflight OPTIONS succeeds without auth and exposes PostgREST headers", %{conn: conn} do
      resp =
        conn
        |> put_req_header("origin", "http://allowed.test")
        |> put_req_header("access-control-request-method", "GET")
        |> options("/rest/v1/gb_rest_test_projects")

      assert resp.status == 204
      assert get_resp_header(resp, "access-control-allow-origin") == ["http://allowed.test"]

      [allow_headers] = get_resp_header(resp, "access-control-allow-headers")
      assert allow_headers =~ "Prefer"
      assert allow_headers =~ "Accept-Profile"

      [expose_headers] = get_resp_header(resp, "access-control-expose-headers")
      assert expose_headers =~ "Content-Range"
      assert expose_headers =~ "Content-Location"
      assert expose_headers =~ "Proxy-Status"
    end

    test "non-preflight OPTIONS requires auth in :api_key mode and returns Allow when authenticated",
         %{conn: conn} do
      unauth = options(conn, "/rest/v1/gb_rest_test_projects")
      assert unauth.status == 401
      assert json_response(unauth, 401)["code"] == "PGRST302"

      %{token: token} = api_key_fixture()

      auth =
        build_conn()
        |> auth_conn(token)
        |> options("/rest/v1/gb_rest_test_projects")

      assert auth.status == 200
      [allow] = get_resp_header(auth, "allow")
      assert allow =~ "GET"
      assert allow =~ "POST"
    end
  end

  describe "rate limiting" do
    test "returns 429 PGRST429 with retry-after when bucket limit is exceeded", %{conn: conn} do
      prev_rl = Application.get_env(:goodbase, RateLimit, [])

      Application.put_env(
        :goodbase,
        RateLimit,
        Keyword.merge(prev_rl, enabled: true, buckets: [api: [window_seconds: 60, limit: 1]])
      )

      RateLimit.reset()

      on_exit(fn ->
        Application.put_env(:goodbase, RateLimit, prev_rl)
        RateLimit.reset()
      end)

      %{token: token} = api_key_fixture()

      first = conn |> auth_conn(token) |> get("/rest/v1/gb_rest_test_projects")
      assert first.status == 200

      second = build_conn() |> auth_conn(token) |> get("/rest/v1/gb_rest_test_projects")
      assert second.status == 429
      assert get_resp_header(second, "proxy-status") == ["PostgREST; error=PGRST429"]
      assert [_retry_after] = get_resp_header(second, "retry-after")
      assert json_response(second, 429)["code"] == "PGRST429"
    end
  end

  describe "RPC functions and raw form body preservation" do
    test "declared read RPC enforces scope and permission", %{conn: conn} do
      %{token: admin_token} = api_key_fixture(scopes: ["api:read"])

      ok =
        conn
        |> auth_conn(admin_token)
        |> get("/rest/v1/rpc/gb_rest_test_echo?msg=hello")

      assert json_response(ok, 200) == "hello"

      %{token: no_perm_token} = api_key_fixture(permissions: ["api_keys:use"])

      denied =
        build_conn()
        |> auth_conn(no_perm_token)
        |> get("/rest/v1/rpc/gb_rest_test_echo?msg=hello")

      assert denied.status == 403
      assert json_response(denied, 403)["code"] == "42501"
    end

    test "POST /rpc with application/x-www-form-urlencoded preserves repeated VARIADIC keys before Plug.Parsers",
         %{conn: conn} do
      %{token: admin_token} = api_key_fixture(scopes: ["api:write"])

      resp =
        conn
        |> auth_conn(admin_token)
        |> put_req_header("content-type", "application/x-www-form-urlencoded")
        |> post("/rest/v1/rpc/gb_rest_test_join_tags", "tags=alpha&tags=beta&tags=gamma")

      assert json_response(resp, 200) == "alpha,beta,gamma"

      %{token: member_token} =
        api_key_fixture(permissions: ["api_keys:use", "pgrest_test:view"], scopes: ["api:write"])

      denied =
        build_conn()
        |> auth_conn(member_token)
        |> put_req_header("content-type", "application/x-www-form-urlencoded")
        |> post("/rest/v1/rpc/gb_rest_test_join_tags", "tags=alpha")

      assert denied.status == 403
      assert json_response(denied, 403)["code"] == "42501"
    end

    test "introspected RPC obeys function_permissions and fails closed when omitted", %{
      conn: conn
    } do
      %{token: token} = api_key_fixture(scopes: ["api:read"])

      ok =
        conn
        |> auth_conn(token)
        |> get("/rest/v1/rpc/gb_rest_test_introspected?val=21")

      assert json_response(ok, 200) == 42

      enable_pgrest!(
        introspect: [only: ["gb_rest_test_introspected"]],
        function_permissions: %{}
      )

      denied =
        build_conn()
        |> auth_conn(token)
        |> get("/rest/v1/rpc/gb_rest_test_introspected?val=21")

      assert denied.status == 403
      assert json_response(denied, 403)["code"] == "42501"
    end
  end

  describe "custom auth plug" do
    defmodule CountingAuthPlug do
      @behaviour Plug

      alias GoodBase.Accounts.Scope
      alias GoodBase.Authorization

      @impl Plug
      def init(opts) do
        send(opts[:test_pid], :custom_auth_init)
        opts
      end

      @impl Plug
      def call(conn, opts) do
        {:ok, scope} = Authorization.load_scope(Scope.for_user(opts[:user]), opts[:account])

        conn
        |> Plug.Conn.assign(:current_api_key, opts[:api_key])
        |> Plug.Conn.assign(:current_account, opts[:account])
        |> Plug.Conn.assign(:current_user, opts[:user])
        |> Plug.Conn.assign(:current_scope, scope)
      end
    end

    test "initializes custom auth plug once in Config.refresh!/0 and reuses opts across requests" do
      %{account: account, user: user, api_key: api_key} = api_key_fixture()
      Repo.insert!(%TestProject{name: "Custom Auth Project", account_id: account.id})

      enable_pgrest!(
        auth:
          {CountingAuthPlug, [test_pid: self(), account: account, user: user, api_key: api_key]}
      )

      assert_received :custom_auth_init

      first = build_conn() |> get("/rest/v1/gb_rest_test_projects?select=name")
      assert [%{"name" => "Custom Auth Project"}] = json_response(first, 200)

      second = build_conn() |> get("/rest/v1/gb_rest_test_projects?select=name")
      assert [%{"name" => "Custom Auth Project"}] = json_response(second, 200)

      refute_received :custom_auth_init
    end
  end
end
