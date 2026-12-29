defmodule GoodBaseWeb.AdminMCPTest do
  use GoodBaseWeb.MCPCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import GoodBase.DebugLogFixtures
  import GoodBase.MCPEnv, only: [put_admin_mcp_server: 1]
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts
  alias GoodBase.DebugLog
  alias GoodBase.DebugLog.Registry, as: DebugLogRegistry
  alias GoodBase.FeatureFlags
  alias GoodBase.FeatureFlags.{Definition, Rollout}
  alias GoodBase.Oauth
  alias GoodBase.Oauth.{Consent, TokenResource}
  alias GoodBase.Repo
  alias GoodBase.Settings
  alias GoodBase.Settings.Cache, as: SettingsCache
  alias GoodBase.Settings.Setting
  alias GoodBase.TestEnv
  alias GoodBaseWeb.OauthFlow

  defmodule CatalogTestSource do
    @behaviour GoodBase.FeatureFlags.Source

    @impl true
    def key, do: "mcp_catalog_test"

    @impl true
    def name, do: "Billing"

    @impl true
    def flags do
      [
        %Definition{
          name: "catalog_configured_flag",
          description: "Configured catalog flag.",
          owner: "billing",
          sunset_on: ~D[2099-12-31]
        },
        %Definition{
          name: "catalog_past_sunset_flag",
          description: "Past sunset catalog flag.",
          owner: "ops",
          sunset_on: ~D[2020-01-15]
        },
        %Definition{
          name: "catalog_unconfigured_flag",
          description: "Declared in catalog only.",
          owner: "growth",
          sunset_on: nil
        },
        %Definition{
          name: "catalog_unconfigured_past_sunset_flag",
          description: "Declared in catalog only and already past sunset.",
          owner: "ops",
          sunset_on: ~D[2020-01-15]
        }
      ]
    end
  end

  defmodule PrivateSettings do
    @behaviour GoodBase.Settings.Source

    @impl true
    def key, do: "private"

    @impl true
    def name, do: "Private"

    @impl true
    def settings do
      [
        %Setting{
          key: "private:pin",
          label: "Pin",
          type: :secret,
          default: "default-pin",
          config: [:goodbase, __MODULE__, :pin]
        },
        %Setting{
          key: "private:note",
          label: "Note",
          type: :string,
          redact: true,
          default: "default-note",
          config: [:goodbase, __MODULE__, :note]
        },
        %Setting{key: "private:plain", label: "Plain", type: :string, default: "visible"}
      ]
    end
  end

  defp challenge(conn) do
    assert [value] = get_resp_header(conn, "www-authenticate")
    value
  end

  defp error_body(conn, status), do: json_response(conn, status)["error"]

  defp threshold_including_score(score) do
    pct = min(99.99, (score + 100) / 100)
    {:ok, basis_points} = Rollout.parse_percentage(pct)
    {pct, basis_points}
  end

  defp with_catalog_sources(sources) do
    previous = Application.get_env(:goodbase, GoodBase.FeatureFlags)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:goodbase, GoodBase.FeatureFlags, previous),
        else: Application.delete_env(:goodbase, GoodBase.FeatureFlags)
    end)

    Application.put_env(:goodbase, GoodBase.FeatureFlags, sources: sources)
  end

  describe "when admin_server is not configured (default)" do
    test "POST /admin/mcp and admin discovery metadata return 404" do
      conn = post_admin_mcp(build_conn(), nil, call("whoami", 1))
      assert error_body(conn, 404) == "not_found"
      assert get_resp_header(conn, "www-authenticate") == []

      for path <- [
            "/.well-known/oauth-protected-resource/admin/mcp",
            "/admin/mcp/.well-known/oauth-protected-resource",
            "/.well-known/oauth-authorization-server/admin/mcp",
            "/admin/mcp/.well-known/oauth-authorization-server"
          ] do
        conn = get(build_conn(), path)
        assert error_body(conn, 404) == "not_found", "#{path} returned #{conn.status}"
      end
    end

    test "authorize refuses /admin/oauth/authorize and /oauth/authorize for /admin/mcp" do
      superadmin = superadmin_fixture()
      params = OauthFlow.admin_authorize_params()

      conn =
        OauthFlow.authorize(superadmin, Map.delete(params, "resource"), "/admin/oauth/authorize")

      assert conn.status == 400
      assert conn.resp_body =~ "invalid_target"

      conn = OauthFlow.authorize(superadmin, params, "/oauth/authorize")
      assert conn.status == 400
      assert conn.resp_body =~ "invalid_target"
    end
  end

  describe "when admin_server is configured" do
    setup do
      put_admin_mcp_server(GoodBase.MCPFixtures.AdminServer)
      superadmin = superadmin_fixture()
      %{superadmin: superadmin}
    end

    test "discovery metadata advertises /admin/mcp and /admin/oauth/* endpoints" do
      for path <- [
            "/.well-known/oauth-protected-resource/admin/mcp",
            "/admin/mcp/.well-known/oauth-protected-resource"
          ] do
        body = build_conn() |> get(path) |> json_response(200)
        assert body["resource"] == Oauth.admin_mcp_url()
        assert body["authorization_servers"] == [Oauth.admin_issuer()]
        assert body["scopes_supported"] == ["mcp:read", "mcp:write"]
      end

      for path <- [
            "/.well-known/oauth-authorization-server/admin/mcp",
            "/admin/mcp/.well-known/oauth-authorization-server"
          ] do
        body = build_conn() |> get(path) |> json_response(200)
        assert body["issuer"] == Oauth.admin_issuer()
        assert body["authorization_endpoint"] == Oauth.issuer() <> "/admin/oauth/authorize"
        assert body["token_endpoint"] == Oauth.issuer() <> "/admin/oauth/token"
        assert body["code_challenge_methods_supported"] == ["S256"]
      end
    end

    test "unauthenticated /admin/mcp challenges with the admin protected-resource metadata URL" do
      conn = post_admin_mcp(build_conn(), nil, call("whoami", 1))
      assert error_body(conn, 401) == "invalid_request"

      assert challenge(conn) =~
               ~s(resource_metadata="#{Oauth.admin_protected_resource_metadata_url()}")
    end

    test "a superadmin with no account memberships completes OAuth and calls whoami", %{
      superadmin: superadmin
    } do
      token = admin_access_token(superadmin, scope: "mcp:read")

      assert %{
               "email" => email,
               "superadmin" => true,
               "scopes" => ["mcp:read"]
             } = call_admin_tool(token, "whoami")

      assert email == superadmin.email
    end

    test "consent screen renders installation-admin copy and Deny sends admin iss", %{
      superadmin: superadmin
    } do
      params =
        OauthFlow.admin_authorize_params(%{"state" => "st-1"})
        |> Map.delete("resource")

      conn = OauthFlow.authorize(superadmin, params, "/admin/oauth/authorize")
      assert redirected_to(conn) == "/oauth/consent"

      {:ok, view, _html} = conn |> recycle() |> live("/oauth/consent")
      assert has_element?(view, "#oauth-consent-title", "installation admin tools")
      assert has_element?(view, "#oauth-consent-admin", "Installation admin (superadmin)")
      assert has_element?(view, "#oauth-consent-resource", Oauth.admin_mcp_url())
      refute has_element?(view, "#oauth-consent-account")

      {:error, {:redirect, %{to: deny_url}}} =
        view |> element("#oauth-consent-deny") |> render_click()

      query = deny_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert query["error"] == "access_denied"
      assert query["state"] == "st-1"
      assert query["iss"] == Oauth.admin_issuer()
    end

    test "non-superadmins are refused at authorize even if they own an account" do
      user = user_fixture()
      account = account_fixture()
      account_user_fixture(user, account, :owner)
      params = OauthFlow.admin_authorize_params()

      conn = OauthFlow.authorize(user, Map.delete(params, "resource"), "/admin/oauth/authorize")
      assert conn.status == 400
      assert conn.resp_body =~ "invalid_target"

      conn = OauthFlow.authorize(user, params, "/oauth/authorize")
      assert conn.status == 400
      assert conn.resp_body =~ "invalid_target"
    end

    test "tokens are strictly isolated between /admin/mcp and /accounts/:slug/mcp", %{
      superadmin: superadmin
    } do
      account = account_fixture()
      account_user_fixture(superadmin, account, :owner)

      account_token = access_token(superadmin, account)
      admin_token = admin_access_token(superadmin)

      conn = post_admin_mcp(build_conn(), account_token, call("whoami", 1))
      assert error_body(conn, 401) == "invalid_token"

      conn = post_mcp(build_conn(), account, admin_token, call("whoami", 1))
      assert error_body(conn, 401) == "invalid_token"
    end

    test "admin keys and service account keys are refused at /admin/mcp", %{
      superadmin: superadmin
    } do
      scopes = ["mcp:read", "mcp:write", "api:read"]
      {_key, admin} = admin_api_key_fixture(superadmin)
      service = service_account_api_key_fixture(account_fixture(), scopes: scopes)

      for token <- [admin, service] do
        conn = post_admin_mcp(build_conn(), token, call("whoami", 1))
        assert error_body(conn, 401) == "invalid_token"
      end
    end

    test "an admin authorization code cannot be redeemed at an account token endpoint", %{
      superadmin: superadmin
    } do
      account = account_fixture()
      account_user_fixture(superadmin, account, :owner)
      {verifier, challenge} = OauthFlow.pkce_pair()

      params =
        OauthFlow.admin_authorize_params(%{"code_challenge" => challenge})
        |> Map.delete("resource")

      code =
        superadmin
        |> OauthFlow.authorize(params, "/admin/oauth/authorize")
        |> OauthFlow.allow_consent()
        |> OauthFlow.code_from_redirect()

      conn =
        post(build_conn(), "/accounts/#{account.slug}/oauth/token", %{
          "grant_type" => "authorization_code",
          "code" => code,
          "redirect_uri" => Oauth.redirect_uri(),
          "client_id" => Oauth.client_id(),
          "code_verifier" => verifier
        })

      assert error_body(conn, 400) == "invalid_target"
    end

    test "account codes and mismatched resources are rejected at /admin/oauth/*", %{
      superadmin: superadmin
    } do
      account = account_fixture()
      account_user_fixture(superadmin, account, :owner)
      account_resource = Oauth.account_mcp_url(account.slug)
      {verifier, challenge} = OauthFlow.pkce_pair()

      account_code =
        superadmin
        |> OauthFlow.authorize(
          OauthFlow.authorize_params(account, %{"code_challenge" => challenge})
        )
        |> OauthFlow.allow_consent()
        |> OauthFlow.code_from_redirect()

      redeem_conn =
        post(build_conn(), "/admin/oauth/token", %{
          "grant_type" => "authorization_code",
          "code" => account_code,
          "redirect_uri" => Oauth.redirect_uri(),
          "client_id" => Oauth.client_id(),
          "code_verifier" => verifier
        })

      assert error_body(redeem_conn, 400) == "invalid_target"

      auth_mismatch =
        OauthFlow.authorize(
          superadmin,
          OauthFlow.admin_authorize_params(%{"resource" => account_resource}),
          "/admin/oauth/authorize"
        )

      assert auth_mismatch.status == 400
      assert auth_mismatch.resp_body =~ "invalid_target"

      {admin_verifier, admin_challenge} = OauthFlow.pkce_pair()

      admin_code =
        superadmin
        |> OauthFlow.authorize(
          OauthFlow.admin_authorize_params(%{"code_challenge" => admin_challenge})
          |> Map.delete("resource"),
          "/admin/oauth/authorize"
        )
        |> OauthFlow.allow_consent()
        |> OauthFlow.code_from_redirect()

      token_mismatch =
        post(build_conn(), "/admin/oauth/token", %{
          "grant_type" => "authorization_code",
          "code" => admin_code,
          "redirect_uri" => Oauth.redirect_uri(),
          "client_id" => Oauth.client_id(),
          "code_verifier" => admin_verifier,
          "resource" => account_resource
        })

      assert error_body(token_mismatch, 400) == "invalid_target"
    end

    test "POST /admin/oauth/token rejects refresh and code exchanges when admin_server is unset",
         %{
           superadmin: superadmin
         } do
      %{"refresh_token" => refresh_token} = OauthFlow.admin_token_response(superadmin)

      put_admin_mcp_server(nil)

      conn =
        post(build_conn(), "/admin/oauth/token", %{
          "grant_type" => "refresh_token",
          "refresh_token" => refresh_token,
          "client_id" => Oauth.client_id()
        })

      assert error_body(conn, 400) == "invalid_target"
    end

    test "revoking superadmin blocks in-flight authorization_code exchange and leaves no access token",
         %{superadmin: superadmin} do
      {verifier, challenge} = OauthFlow.pkce_pair()

      code =
        superadmin
        |> OauthFlow.authorize(
          OauthFlow.admin_authorize_params(%{"code_challenge" => challenge})
          |> Map.delete("resource"),
          "/admin/oauth/authorize"
        )
        |> OauthFlow.allow_consent()
        |> OauthFlow.code_from_redirect()

      {:ok, _user} = Accounts.set_superadmin(superadmin, false)

      conn =
        post(build_conn(), "/admin/oauth/token", %{
          "grant_type" => "authorization_code",
          "code" => code,
          "redirect_uri" => Oauth.redirect_uri(),
          "client_id" => Oauth.client_id(),
          "code_verifier" => verifier
        })

      assert error_body(conn, 400) == "invalid_grant"
      refute Repo.exists?(from(t in TokenResource, where: t.type == "access_token"))
    end

    test "admin /oauth/consent refuses non-superadmins and post-mount superadmin revocation", %{
      superadmin: superadmin
    } do
      non_admin = user_fixture()

      non_admin_conn =
        build_conn()
        |> GoodBaseWeb.ConnCase.log_in_user(non_admin)
        |> Plug.Test.init_test_session(%{
          "oauth_authorize_params" => OauthFlow.admin_authorize_params(),
          "oauth_authorize_path" => "/admin/oauth/authorize"
        })

      assert {:error, {:redirect, %{to: "/"}}} = live(non_admin_conn, "/oauth/consent")

      params = OauthFlow.admin_authorize_params() |> Map.delete("resource")
      consent_redirect = OauthFlow.authorize(superadmin, params, "/admin/oauth/authorize")
      assert redirected_to(consent_redirect) == "/oauth/consent"
      {:ok, view, _html} = consent_redirect |> recycle() |> live("/oauth/consent")

      {:ok, _user} = Accounts.set_superadmin(superadmin, false)

      assert {:error, {:redirect, %{to: "/"}}} =
               view |> element("#oauth-consent-allow") |> render_click()

      assert Repo.all(Consent) == []
    end

    test "revoking superadmin immediately blocks /admin/mcp and refresh tokens", %{
      superadmin: superadmin
    } do
      %{"access_token" => access_token, "refresh_token" => refresh_token} =
        OauthFlow.admin_token_response(superadmin)

      assert %{"pong" => true} = call_admin_tool(access_token, "admin_ping")

      {:ok, _user} = Accounts.set_superadmin(superadmin, false)

      conn = post_admin_mcp(build_conn(), access_token, call("admin_ping", 1))
      assert error_body(conn, 404) == "not_found"
      assert get_resp_header(conn, "www-authenticate") == []

      refresh_conn =
        post(build_conn(), "/admin/oauth/token", %{
          "grant_type" => "refresh_token",
          "refresh_token" => refresh_token,
          "client_id" => Oauth.client_id()
        })

      assert error_body(refresh_conn, 400) == "invalid_grant"
    end

    test "OAuth read/write scopes are enforced on /admin/mcp", %{superadmin: superadmin} do
      read_token = admin_access_token(superadmin, scope: "mcp:read")
      write_token = admin_access_token(superadmin, scope: "mcp:write")

      assert %{"pong" => true} = call_admin_tool(read_token, "admin_ping")

      conn = post_admin_mcp(build_conn(), read_token, call("admin_write", 1, %{"note" => "hi"}))
      assert error_body(conn, 403) == "insufficient_scope"
      assert challenge(conn) =~ ~s(scope="mcp:write")

      assert challenge(conn) =~
               ~s(resource_metadata="#{Oauth.admin_protected_resource_metadata_url()}")

      conn = post_admin_mcp(build_conn(), write_token, call("admin_ping", 1))
      assert error_body(conn, 403) == "insufficient_scope"
      assert challenge(conn) =~ ~s(scope="mcp:read")

      assert %{"saved" => "hi"} = call_admin_tool(write_token, "admin_write", %{"note" => "hi"})

      listed = fn token ->
        build_conn()
        |> post_admin_mcp(token, request(1, "tools/list"))
        |> json_response(200)
        |> get_in(["result", "tools"])
        |> Enum.map(& &1["name"])
      end

      assert "admin_ping" in listed.(read_token)
      refute "admin_write" in listed.(read_token)

      assert "admin_write" in listed.(write_token)
      refute "admin_ping" in listed.(write_token)
    end

    test "tools/list isolates admin tools from account tools", %{superadmin: superadmin} do
      account = account_fixture()
      account_user_fixture(superadmin, account, :owner)

      admin_token = admin_access_token(superadmin)
      account_token = access_token(superadmin, account)

      admin_tools =
        build_conn()
        |> post_admin_mcp(admin_token, request(1, "tools/list"))
        |> json_response(200)
        |> get_in(["result", "tools"])
        |> Enum.map(& &1["name"])

      account_tools =
        build_conn()
        |> post_mcp(account, account_token, request(1, "tools/list"))
        |> json_response(200)
        |> get_in(["result", "tools"])
        |> Enum.map(& &1["name"])

      assert "list_debug_log_entries" in admin_tools
      assert "get_debug_log_entry" in admin_tools
      assert "list_debug_log_events" in admin_tools
      refute "list_notes" in admin_tools

      assert "list_notes" in account_tools
      refute "list_debug_log_entries" in account_tools
      refute "admin_ping" in account_tools
    end
  end

  describe "GoodBase.MCP.AdminTools.DebugLog" do
    setup do
      put_admin_mcp_server(GoodBase.MCP.DefaultAdminServer)
      superadmin = superadmin_fixture()
      token = admin_access_token(superadmin, scope: "mcp:read")
      %{superadmin: superadmin, token: token}
    end

    test "list_debug_log_events returns registered events and capture status", %{token: token} do
      original_handlers = DebugLogRegistry.handlers()
      original_capture = DebugLogRegistry.capture()

      on_exit(fn ->
        DebugLogRegistry.reset()

        if original_handlers != [] or original_capture != [] do
          DebugLog.register(
            handlers: Enum.reject(original_handlers, &(&1 == GoodBase.DebugLog.Handlers.Generic)),
            capture: original_capture
          )
        end
      end)

      :ok = DebugLog.register(capture: [[:my_app, :mcp_probe, :stop]])

      result = call_admin_tool(token, "list_debug_log_events")
      assert "my_app.mcp_probe.stop" in result["events"]
      assert is_boolean(result["capture_enabled"])
    end

    test "list_debug_log_entries filters installation-wide entries and paginates ties cleanly", %{
      token: token
    } do
      account_a = Ecto.UUID.generate()
      account_b = Ecto.UUID.generate()
      same_time = ~U[2026-12-10 12:00:00.000000Z]
      earlier = ~U[2026-12-10 11:00:00.000000Z]

      e1 =
        entry_fixture(%{
          event: "app.job.stop",
          level: "error",
          account_id: account_a,
          correlation_id: "corr-1",
          occurred_at: earlier,
          data: %{"secret_payload" => "only-in-detail"}
        })

      e2 =
        entry_fixture(%{
          event: "app.job.stop",
          level: "info",
          account_id: account_b,
          correlation_id: "corr-2",
          occurred_at: same_time,
          data: %{"n" => 2}
        })

      e3 =
        entry_fixture(%{
          event: "app.other.stop",
          level: "info",
          account_id: account_b,
          correlation_id: "corr-2",
          occurred_at: same_time,
          data: %{"n" => 3}
        })

      page1 = call_admin_tool(token, "list_debug_log_entries", %{"limit" => 2})
      assert length(page1["entries"]) == 2
      assert is_binary(page1["next_before"])
      refute Map.has_key?(hd(page1["entries"]), "data")

      page2 =
        call_admin_tool(token, "list_debug_log_entries", %{
          "limit" => 2,
          "before" => page1["next_before"]
        })

      assert page2["next_before"] == nil
      all_ids = Enum.map(page1["entries"] ++ page2["entries"], & &1["id"])
      assert Enum.sort(all_ids) == Enum.sort([e1.id, e2.id, e3.id])
      assert List.last(all_ids) == e1.id

      filtered =
        call_admin_tool(token, "list_debug_log_entries", %{
          "event" => "app.job.stop",
          "level" => "error",
          "account_id" => account_a,
          "correlation_id" => "corr-1",
          "since" => "2026-12-10T10:30:00Z",
          "until" => "2026-12-10T11:30:00Z"
        })

      assert Enum.map(filtered["entries"], & &1["id"]) == [e1.id]
    end

    test "list_debug_log_entries returns tool errors for invalid UUID, timestamp, or cursor", %{
      token: token
    } do
      for {args, expected} <- [
            {%{"account_id" => "not-a-uuid"}, "account_id"},
            {%{"since" => "yesterday"}, "since"},
            {%{"until" => "nope"}, "until"},
            {%{"before" => "garbage"}, "before"}
          ] do
        conn =
          post_admin_mcp(build_conn(), token, call("list_debug_log_entries", 1, args))

        body = json_response(conn, 200)
        assert body["result"]["isError"] == true
        assert hd(body["result"]["content"])["text"] =~ expected
      end
    end

    test "get_debug_log_entry returns full payload and errors cleanly on missing or invalid id",
         %{
           token: token
         } do
      entry =
        entry_fixture(%{
          event: "goodbase_web.exception",
          level: "error",
          correlation_id: "req-99",
          data: %{"message" => "boom", "status" => 500}
        })

      detail = call_admin_tool(token, "get_debug_log_entry", %{"id" => entry.id})
      assert detail["id"] == entry.id
      assert detail["event"] == "goodbase_web.exception"
      assert detail["correlation_id"] == "req-99"
      assert detail["data"] == %{"message" => "boom", "status" => 500}
      assert is_binary(detail["inserted_at"])

      for bad_id <- [Ecto.UUID.generate(), "not-a-uuid"] do
        conn =
          post_admin_mcp(build_conn(), token, call("get_debug_log_entry", 1, %{"id" => bad_id}))

        body = json_response(conn, 200)
        assert body["result"]["isError"] == true
        assert hd(body["result"]["content"])["text"] =~ "not found"
      end
    end
  end

  describe "GoodBase.MCP.AdminTools.Workflows" do
    setup do
      put_admin_mcp_server(GoodBase.MCP.DefaultAdminServer)
      superadmin = superadmin_fixture()
      token = admin_access_token(superadmin, scope: "mcp:read")
      %{token: token}
    end

    defp insert_workflow_run(status, opts \\ []) do
      id = Ecto.UUID.generate()
      slug = Keyword.get(opts, :flow_slug, "audit_deliver")
      started_at = Keyword.get(opts, :started_at, DateTime.add(DateTime.utc_now(), -60))
      finished_at = DateTime.add(started_at, 2)

      Repo.insert_all(
        "runs",
        [
          %{
            run_id: Ecto.UUID.dump!(id),
            flow_slug: slug,
            status: status,
            input: %{"entry" => %{"action" => "thing.done"}},
            output: if(status == "completed", do: %{"ok" => true}),
            started_at: started_at,
            completed_at: if(status == "completed", do: finished_at),
            failed_at: if(status == "failed", do: finished_at)
          }
        ],
        prefix: "pgflow"
      )

      if error = opts[:error] do
        Repo.insert_all(
          "step_states",
          [
            %{
              run_id: Ecto.UUID.dump!(id),
              flow_slug: slug,
              step_slug: slug,
              status: "failed",
              initial_tasks: 1,
              remaining_tasks: 1,
              error_message: error,
              created_at: started_at,
              started_at: started_at,
              failed_at: finished_at
            }
          ],
          prefix: "pgflow"
        )
      end

      id
    end

    defp insert_workflow_worker(queue_name, opts \\ []) do
      id = Ecto.UUID.generate()
      now = DateTime.utc_now()
      heartbeat_at = Keyword.get(opts, :last_heartbeat_at, now)

      Repo.insert_all(
        "workers",
        [
          %{
            worker_id: Ecto.UUID.dump!(id),
            queue_name: queue_name,
            function_name: Keyword.get(opts, :function_name, "elixir:GoodBase.Audit.DeliverJob"),
            started_at: Keyword.get(opts, :started_at, DateTime.add(now, -300)),
            last_heartbeat_at: heartbeat_at
          }
        ],
        prefix: "pgflow"
      )

      id
    end

    test "get_workflows_overview and list_workflow_workers report pgflow state", %{token: token} do
      _completed = insert_workflow_run("completed")
      _failed = insert_workflow_run("failed", error: "boom")
      w1 = insert_workflow_worker("audit_deliver")

      _w2 =
        insert_workflow_worker("audit_deliver",
          last_heartbeat_at: DateTime.add(DateTime.utc_now(), -120)
        )

      overview = call_admin_tool(token, "get_workflows_overview")
      assert overview["metrics"]["failed_runs_24h"] >= 1
      assert overview["metrics"]["completed_runs_24h"] >= 1
      assert Enum.any?(overview["definitions"], &(&1["flow_slug"] == "audit_deliver"))

      workers = call_admin_tool(token, "list_workflow_workers", %{"limit" => 10})
      assert [worker | _] = Enum.filter(workers["workers"], &(&1["worker_id"] == w1))
      assert worker["queue_name"] == "audit_deliver"
      assert is_binary(worker["health_status"])
      assert is_binary(worker["last_heartbeat_at"])
      assert is_integer(worker["active_tasks"])
      assert is_integer(worker["completed_tasks_24h"])

      limited = call_admin_tool(token, "list_workflow_workers", %{"limit" => 1})
      assert length(limited["workers"]) == 1
    end

    test "list_workflow_runs filters, paginates, omits input/output, and validates cursor", %{
      token: token
    } do
      t1 = DateTime.add(DateTime.utc_now(), -180)
      t2 = DateTime.add(DateTime.utc_now(), -120)
      t3 = DateTime.add(DateTime.utc_now(), -60)

      r1 = insert_workflow_run("failed", started_at: t1, error: "err 1")
      r2 = insert_workflow_run("completed", started_at: t2)
      r3 = insert_workflow_run("failed", started_at: t3, error: "err 3")

      failed_page1 =
        call_admin_tool(token, "list_workflow_runs", %{
          "status" => "failed",
          "flow_slug" => "audit_deliver",
          "limit" => 1
        })

      assert [first] = failed_page1["runs"]
      assert first["run_id"] == r3
      refute Map.has_key?(first, "input")
      refute Map.has_key?(first, "output")
      assert failed_page1["next_after"] == r3

      failed_page2 =
        call_admin_tool(token, "list_workflow_runs", %{
          "status" => "failed",
          "flow_slug" => "audit_deliver",
          "after" => failed_page1["next_after"],
          "limit" => 5
        })

      ids2 = Enum.map(failed_page2["runs"], & &1["run_id"])
      assert r1 in ids2
      refute r2 in ids2
      refute r3 in ids2

      bad =
        post_admin_mcp(
          build_conn(),
          token,
          call("list_workflow_runs", 1, %{"after" => "not-a-uuid"})
        )

      body = json_response(bad, 200)
      assert body["result"]["isError"] == true
      assert hd(body["result"]["content"])["text"] =~ "after"
    end

    test "get_workflow_run returns step errors, input, and errors cleanly when missing", %{
      token: token
    } do
      run_id = insert_workflow_run("failed", error: "upstream timeout")

      detail = call_admin_tool(token, "get_workflow_run", %{"id" => run_id})
      assert detail["run_id"] == run_id
      assert detail["flow_slug"] == "audit_deliver"
      assert detail["status"] == "failed"
      assert detail["input"] == %{"entry" => %{"action" => "thing.done"}}

      assert [%{"step_slug" => "audit_deliver", "error_message" => "upstream timeout"}] =
               detail["step_states"]

      for bad_id <- [Ecto.UUID.generate(), "nope"] do
        conn = post_admin_mcp(build_conn(), token, call("get_workflow_run", 1, %{"id" => bad_id}))
        body = json_response(conn, 200)
        assert body["result"]["isError"] == true
        assert hd(body["result"]["content"])["text"] =~ "not found"
      end
    end
  end

  describe "GoodBase.MCP.AdminTools.Settings" do
    setup do
      put_admin_mcp_server(GoodBase.MCP.DefaultAdminServer)
      superadmin = superadmin_fixture()
      read_token = admin_access_token(superadmin, scope: "mcp:read")
      rw_token = admin_access_token(superadmin, scope: "mcp:read mcp:write")

      original_debug_log = Application.get_env(:goodbase, GoodBase.DebugLog)
      original_env = System.get_env("DEBUG_LOG_RETENTION_DAYS")

      on_exit(fn ->
        if original_debug_log,
          do: Application.put_env(:goodbase, GoodBase.DebugLog, original_debug_log),
          else: Application.delete_env(:goodbase, GoodBase.DebugLog)

        if original_env,
          do: System.put_env("DEBUG_LOG_RETENTION_DAYS", original_env),
          else: System.delete_env("DEBUG_LOG_RETENTION_DAYS")

        SettingsCache.delete("debug_log:retention_days")
        SettingsCache.delete("auth:password_enabled")
        SettingsCache.delete("auth:magic_link_enabled")
      end)

      %{read_token: read_token, rw_token: rw_token}
    end

    test "list_settings returns grouped settings and filters by source", %{read_token: token} do
      all = call_admin_tool(token, "list_settings")
      source_keys = Enum.map(all["sources"], & &1["key"])
      assert "debug_log" in source_keys
      assert "rate_limit" in source_keys

      filtered = call_admin_tool(token, "list_settings", %{"source" => "debug_log"})
      assert [%{"key" => "debug_log", "settings" => settings}] = filtered["sources"]
      assert Enum.any?(settings, &(&1["key"] == "debug_log:retention_days"))

      bad = post_admin_mcp(build_conn(), token, call("list_settings", 1, %{"source" => "nope"}))
      body = json_response(bad, 200)
      assert body["result"]["isError"] == true
      assert hd(body["result"]["content"])["text"] =~ "Unknown settings source"
    end

    test "update_setting and reset_setting require mcp:write, enforce validation and env locks",
         %{
           read_token: read_token,
           rw_token: rw_token
         } do
      conn =
        post_admin_mcp(
          build_conn(),
          read_token,
          call("update_setting", 1, %{"key" => "debug_log:retention_days", "value" => "14"})
        )

      assert error_body(conn, 403) == "insufficient_scope"
      assert challenge(conn) =~ ~s(scope="mcp:write")

      updated =
        call_admin_tool(rw_token, "update_setting", %{
          "key" => "debug_log:retention_days",
          "value" => "14"
        })

      assert updated["setting"]["value"] == 14
      assert updated["setting"]["origin"] == "override"
      assert Settings.get("debug_log:retention_days") == 14

      for {args, fragment} <- [
            {%{"key" => "debug_log:retention_days", "value" => "0"}, "at least 1"},
            {%{"key" => "nope:missing", "value" => "1"}, "Unknown setting"}
          ] do
        err_conn = post_admin_mcp(build_conn(), rw_token, call("update_setting", 1, args))
        body = json_response(err_conn, 200)
        assert body["result"]["isError"] == true
        assert hd(body["result"]["content"])["text"] =~ fragment
      end

      reset =
        call_admin_tool(rw_token, "reset_setting", %{"key" => "debug_log:retention_days"})

      assert reset["setting"]["origin"] != "override"

      System.put_env("DEBUG_LOG_RETENTION_DAYS", "30")

      for {tool_name, args} <- [
            {"update_setting", %{"key" => "debug_log:retention_days", "value" => "7"}},
            {"reset_setting", %{"key" => "debug_log:retention_days"}}
          ] do
        locked_conn = post_admin_mcp(build_conn(), rw_token, call(tool_name, 1, args))
        body = json_response(locked_conn, 200)
        assert body["result"]["isError"] == true
        assert hd(body["result"]["content"])["text"] =~ "DEBUG_LOG_RETENTION_DAYS"
      end
    end

    test "no settings tool returns the value of a secret or redacted setting", %{
      rw_token: rw_token
    } do
      TestEnv.put_env_on_exit(:goodbase, Settings, sources: [PrivateSettings])

      TestEnv.put_env_on_exit(:goodbase, PrivateSettings,
        pin: "configured-pin",
        note: "configured-note"
      )

      on_exit(fn -> Enum.each(["private:pin", "private:note"], &SettingsCache.delete/1) end)

      list = fn ->
        call_admin_tool(rw_token, "list_settings", %{"source" => "private"})
      end

      masked = %{
        "value" => "[REDACTED]",
        "base_value" => "[REDACTED]",
        "default" => "[REDACTED]"
      }

      assert [%{"settings" => [pin, note, plain]}] = list.()["sources"]
      assert Map.take(pin, Map.keys(masked)) == masked
      assert Map.take(note, Map.keys(masked)) == masked
      assert pin["origin"] == "config"
      assert plain["value"] == "visible"

      for name <- ["pin", "note"] do
        key = "private:#{name}"

        updated =
          call_admin_tool(rw_token, "update_setting", %{
            "key" => key,
            "value" => "replacement-#{name}"
          })

        assert Settings.get(key) == "replacement-#{name}"
        assert updated["setting"]["origin"] == "override"

        listed = list.()
        reset = call_admin_tool(rw_token, "reset_setting", %{"key" => key})
        assert Settings.get(key) == "configured-#{name}"

        for result <- [updated, listed, reset] do
          refute inspect(result, limit: :infinity, printable_limit: :infinity) =~
                   ~r/(default|configured|replacement)-(pin|note)/
        end
      end
    end

    test "tool arguments stay out of the debug log", %{rw_token: rw_token} do
      TestEnv.put_env_on_exit(:goodbase, Settings, sources: [PrivateSettings])
      on_exit(fn -> SettingsCache.delete("private:pin") end)

      level = Logger.level()
      on_exit(fn -> Logger.configure(level: level) end)
      Logger.configure(level: :debug)

      body = call("update_setting", 1, %{"key" => "private:pin", "value" => "typed-pin"})

      for {token, status} <- [{nil, 401}, {rw_token, 200}] do
        log =
          capture_log(fn ->
            assert build_conn() |> post_admin_mcp(token, body) |> json_response(status)
          end)

        assert log =~ ~s("name" => "update_setting")
        refute log =~ "typed-pin"
      end

      assert Settings.get("private:pin") == "typed-pin"
    end

    test "update_setting enforces Auth cross-setting lockout protection", %{rw_token: rw_token} do
      call_admin_tool(rw_token, "update_setting", %{
        "key" => "auth:password_enabled",
        "value" => "false"
      })

      err_conn =
        post_admin_mcp(
          build_conn(),
          rw_token,
          call("update_setting", 1, %{
            "key" => "auth:magic_link_enabled",
            "value" => "false"
          })
        )

      body = json_response(err_conn, 200)
      assert body["result"]["isError"] == true

      assert hd(body["result"]["content"])["text"] =~
               "At least one ready login method must remain enabled"
    end
  end

  describe "GoodBase.MCP.AdminTools.FeatureFlags" do
    setup do
      put_admin_mcp_server(GoodBase.MCP.DefaultAdminServer)
      superadmin = superadmin_fixture()
      read_token = admin_access_token(superadmin, scope: "mcp:read")
      rw_token = admin_access_token(superadmin, scope: "mcp:read mcp:write")
      %{superadmin: superadmin, read_token: read_token, rw_token: rw_token}
    end

    test "read and write tools manage flags, account lists, scopes, and cache invalidation", %{
      read_token: read_token,
      rw_token: rw_token
    } do
      account_a = account_fixture(%{name: "Alpha Co", slug: "alpha-co"})
      account_b = account_fixture(%{name: "Beta Co", slug: "beta-co"})

      denied =
        post_admin_mcp(
          build_conn(),
          read_token,
          call("create_feature_flag", 1, %{"name" => "new_checkout"})
        )

      assert error_body(denied, 403) == "insufficient_scope"
      assert challenge(denied) =~ ~s(scope="mcp:write")

      del_conn =
        post_admin_mcp(
          build_conn(),
          rw_token,
          call("delete_feature_flag", 1, %{"id" => Ecto.UUID.generate()})
        )

      assert json_response(del_conn, 200)["error"]["code"] == -32_602

      created =
        call_admin_tool(rw_token, "create_feature_flag", %{
          "name" => "new_checkout",
          "description" => "Checkout v2"
        })

      flag_id = created["flag"]["id"]
      assert created["flag"]["name"] == "new_checkout"
      assert created["flag"]["description"] == "Checkout v2"
      assert created["flag"]["enabled"] == false
      assert created["flag"]["account_count"] == 0
      assert created["flag"]["account_allow_count"] == 0
      assert created["flag"]["account_deny_count"] == 0
      assert created["flag"]["accounts"] == []
      refute FeatureFlags.enabled?(:new_checkout, account_a)

      for bad_name <- ["Bad-Name", "new_checkout"] do
        err_conn =
          post_admin_mcp(
            build_conn(),
            rw_token,
            call("create_feature_flag", 1, %{"name" => bad_name})
          )

        body = json_response(err_conn, 200)
        assert body["result"]["isError"] == true
      end

      added =
        call_admin_tool(rw_token, "add_feature_flag_account", %{
          "id" => flag_id,
          "account_slug" => " alpha-co "
        })

      assert added["flag"]["account_count"] == 1
      assert added["flag"]["account_allow_count"] == 1
      assert added["flag"]["account_deny_count"] == 0

      assert [%{"slug" => "alpha-co", "name" => "Alpha Co", "enabled" => true}] =
               added["flag"]["accounts"]

      assert FeatureFlags.enabled?(:new_checkout, account_a)
      refute FeatureFlags.enabled?(:new_checkout, account_b)

      listed = call_admin_tool(read_token, "list_feature_flags")
      assert [flag_row] = Enum.filter(listed["flags"], &(&1["id"] == flag_id))
      assert flag_row["account_count"] == 1
      assert flag_row["account_allow_count"] == 1
      assert flag_row["account_deny_count"] == 0
      assert flag_row["enabled"] == false

      fetched = call_admin_tool(read_token, "get_feature_flag", %{"id" => flag_id})
      assert fetched["flag"]["accounts"] == added["flag"]["accounts"]

      enabled_res =
        call_admin_tool(rw_token, "set_feature_flag_enabled", %{
          "id" => flag_id,
          "enabled" => true
        })

      assert enabled_res["flag"]["enabled"] == true
      assert enabled_res["flag"]["account_count"] == 1
      assert FeatureFlags.enabled?(:new_checkout, account_b)

      disabled_res =
        call_admin_tool(rw_token, "set_feature_flag_enabled", %{
          "id" => flag_id,
          "enabled" => false
        })

      assert disabled_res["flag"]["enabled"] == false
      assert FeatureFlags.enabled?(:new_checkout, account_a)
      refute FeatureFlags.enabled?(:new_checkout, account_b)

      removed =
        call_admin_tool(rw_token, "remove_feature_flag_account", %{
          "id" => flag_id,
          "account_slug" => "alpha-co"
        })

      assert removed["flag"]["account_count"] == 0
      assert removed["flag"]["account_allow_count"] == 0
      assert removed["flag"]["account_deny_count"] == 0
      assert removed["flag"]["accounts"] == []
      refute FeatureFlags.enabled?(:new_checkout, account_a)

      for {tool_name, args, fragment} <- [
            {"get_feature_flag", %{"id" => "not-a-uuid"}, "not found"},
            {"set_feature_flag_enabled", %{"id" => Ecto.UUID.generate(), "enabled" => true},
             "not found"},
            {"add_feature_flag_account", %{"id" => flag_id, "account_slug" => "no-such-slug"},
             "Account not found"},
            {"remove_feature_flag_account", %{"id" => flag_id, "account_slug" => "no-such-slug"},
             "Account not found"}
          ] do
        err_conn = post_admin_mcp(build_conn(), rw_token, call(tool_name, 1, args))
        body = json_response(err_conn, 200)
        assert body["result"]["isError"] == true
        assert hd(body["result"]["content"])["text"] =~ fragment
      end
    end

    test "get_feature_flag resolves by id or name and errors when neither is provided", %{
      read_token: read_token
    } do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "lookup_demo", description: "By ref"})

      by_id = call_admin_tool(read_token, "get_feature_flag", %{"id" => flag.id})
      assert by_id["flag"]["id"] == flag.id
      assert by_id["flag"]["name"] == "lookup_demo"

      by_name = call_admin_tool(read_token, "get_feature_flag", %{"name" => " lookup_demo "})
      assert by_name["flag"]["id"] == flag.id
      assert by_name["flag"]["description"] == "By ref"

      for {args, fragment} <- [
            {%{}, "Provide either id or name"},
            {%{"id" => "   "}, "Provide either id or name"},
            {%{"name" => "does_not_exist"}, "Feature flag not found"}
          ] do
        err_conn = post_admin_mcp(build_conn(), read_token, call("get_feature_flag", 1, args))
        body = json_response(err_conn, 200)
        assert body["result"]["isError"] == true
        assert hd(body["result"]["content"])["text"] =~ fragment
      end
    end

    test "update_feature_flag updates description, requires mcp:write, and validates input", %{
      read_token: read_token,
      rw_token: rw_token
    } do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "editable_flag", description: "Old"})

      denied =
        post_admin_mcp(
          build_conn(),
          read_token,
          call("update_feature_flag", 1, %{"name" => "editable_flag", "description" => "New"})
        )

      assert error_body(denied, 403) == "insufficient_scope"
      assert challenge(denied) =~ ~s(scope="mcp:write")

      updated =
        call_admin_tool(rw_token, "update_feature_flag", %{
          "name" => "editable_flag",
          "description" => "Updated via MCP"
        })

      assert updated["flag"]["id"] == flag.id
      assert updated["flag"]["name"] == "editable_flag"
      assert updated["flag"]["description"] == "Updated via MCP"

      updated_by_id =
        call_admin_tool(rw_token, "update_feature_flag", %{
          "id" => flag.id,
          "description" => "Updated by ID"
        })

      assert updated_by_id["flag"]["description"] == "Updated by ID"

      too_long =
        post_admin_mcp(
          build_conn(),
          rw_token,
          call("update_feature_flag", 1, %{
            "name" => "editable_flag",
            "description" => String.duplicate("a", 501)
          })
        )

      body = json_response(too_long, 200)
      assert body["result"]["isError"] == true
      assert hd(body["result"]["content"])["text"] =~ "description"

      missing_ref =
        post_admin_mcp(
          build_conn(),
          rw_token,
          call("update_feature_flag", 1, %{"description" => "No ref"})
        )

      body = json_response(missing_ref, 200)
      assert body["result"]["isError"] == true
      assert hd(body["result"]["content"])["text"] =~ "Provide either id or name"
    end

    test "set_feature_flag_account_override and evaluate_feature_flag support allow/deny overrides",
         %{read_token: read_token, rw_token: rw_token} do
      account_a = account_fixture(%{name: "Alpha Co", slug: "alpha-tri"})
      account_b = account_fixture(%{name: "Beta Co", slug: "beta-tri"})
      {:ok, flag} = FeatureFlags.create_flag(%{name: "global_rollout", enabled: true})

      denied_override =
        call_admin_tool(rw_token, "set_feature_flag_account_override", %{
          "name" => "global_rollout",
          "account_slug" => "alpha-tri",
          "enabled" => false
        })

      assert denied_override["flag"]["enabled"] == true
      assert denied_override["flag"]["account_count"] == 1
      assert denied_override["flag"]["account_allow_count"] == 0
      assert denied_override["flag"]["account_deny_count"] == 1

      assert [%{"slug" => "alpha-tri", "enabled" => false}] =
               denied_override["flag"]["accounts"]

      refute FeatureFlags.enabled?(:global_rollout, account_a)
      assert FeatureFlags.enabled?(:global_rollout, account_b)

      eval_denied =
        call_admin_tool(read_token, "evaluate_feature_flag", %{
          "name" => "global_rollout",
          "account_slug" => "alpha-tri"
        })

      assert eval_denied == %{
               "flag_name" => "global_rollout",
               "enabled" => false,
               "reason" => "account_override:false",
               "score" => nil,
               "account_slug" => "alpha-tri",
               "user_email" => nil
             }

      eval_global =
        call_admin_tool(read_token, "evaluate_feature_flag", %{
          "id" => flag.id,
          "account_slug" => "beta-tri"
        })

      assert eval_global == %{
               "flag_name" => "global_rollout",
               "enabled" => true,
               "reason" => "global",
               "score" => nil,
               "account_slug" => "beta-tri",
               "user_email" => nil
             }

      eval_no_account =
        call_admin_tool(read_token, "evaluate_feature_flag", %{"name" => "global_rollout"})

      assert eval_no_account == %{
               "flag_name" => "global_rollout",
               "enabled" => true,
               "reason" => "global",
               "score" => nil,
               "account_slug" => nil,
               "user_email" => nil
             }

      eval_missing =
        call_admin_tool(read_token, "evaluate_feature_flag", %{
          "name" => "nonexistent_flag",
          "account_slug" => "alpha-tri"
        })

      assert eval_missing == %{
               "flag_name" => "nonexistent_flag",
               "enabled" => false,
               "reason" => "missing",
               "score" => nil,
               "account_slug" => "alpha-tri",
               "user_email" => nil
             }

      allowed_override =
        call_admin_tool(rw_token, "set_feature_flag_account_override", %{
          "name" => "global_rollout",
          "account_slug" => "beta-tri",
          "enabled" => true
        })

      assert allowed_override["flag"]["account_count"] == 2
      assert allowed_override["flag"]["account_allow_count"] == 1
      assert allowed_override["flag"]["account_deny_count"] == 1

      listed = call_admin_tool(read_token, "list_feature_flags")
      assert [row] = Enum.filter(listed["flags"], &(&1["id"] == flag.id))
      assert row["account_count"] == 2
      assert row["account_allow_count"] == 1
      assert row["account_deny_count"] == 1
      assert row["user_count"] == 0
      assert row["group_count"] == 0

      assert row["rollout"] == %{
               "type" => "none",
               "basis_points" => nil,
               "percentage" => nil
             }

      call_admin_tool(rw_token, "set_feature_flag_enabled", %{
        "name" => "global_rollout",
        "enabled" => false
      })

      eval_allowed =
        call_admin_tool(read_token, "evaluate_feature_flag", %{
          "name" => "global_rollout",
          "account_slug" => "beta-tri"
        })

      assert eval_allowed == %{
               "flag_name" => "global_rollout",
               "enabled" => true,
               "reason" => "account_override:true",
               "score" => nil,
               "account_slug" => "beta-tri",
               "user_email" => nil
             }

      eval_default =
        call_admin_tool(read_token, "evaluate_feature_flag", %{"name" => "global_rollout"})

      assert eval_default == %{
               "flag_name" => "global_rollout",
               "enabled" => false,
               "reason" => "default",
               "score" => nil,
               "account_slug" => nil,
               "user_email" => nil
             }

      removed =
        call_admin_tool(rw_token, "remove_feature_flag_account", %{
          "name" => "global_rollout",
          "account_slug" => "alpha-tri"
        })

      assert removed["flag"]["account_count"] == 1
      assert removed["flag"]["account_allow_count"] == 1
      assert removed["flag"]["account_deny_count"] == 0

      for {args, fragment} <- [
            {%{}, "Provide either id or name"},
            {%{"id" => "not-a-uuid"}, "Feature flag not found"},
            {%{"name" => "global_rollout", "account_slug" => "missing-acct"},
             "Account not found"},
            {%{"name" => "global_rollout", "user_email" => "missing@example.com"},
             "User not found"}
          ] do
        err_conn =
          post_admin_mcp(build_conn(), read_token, call("evaluate_feature_flag", 1, args))

        body = json_response(err_conn, 200)
        assert body["result"]["isError"] == true
        assert hd(body["result"]["content"])["text"] =~ fragment
      end
    end

    test "list_feature_flag_groups returns built-in groups", %{read_token: read_token} do
      res = call_admin_tool(read_token, "list_feature_flag_groups")
      keys = Enum.map(res["groups"], & &1["key"])

      assert "superadmins" in keys
      assert "account_owners" in keys
      assert "active_accounts" in keys
      assert "suspended_accounts" in keys

      for group <- res["groups"] do
        assert is_binary(group["key"])
        assert is_binary(group["label"])
        assert Map.has_key?(group, "description")
      end
    end

    test "user override tools set, flip, remove, enforce mcp:write, and reject unknown emails", %{
      read_token: read_token,
      rw_token: rw_token
    } do
      user = user_fixture(%{email: "flag_user@example.com"})
      {:ok, flag} = FeatureFlags.create_flag(%{name: "user_override_mcp"})

      denied =
        post_admin_mcp(
          build_conn(),
          read_token,
          call("set_feature_flag_user_override", 1, %{
            "name" => "user_override_mcp",
            "user_email" => user.email,
            "enabled" => true
          })
        )

      assert error_body(denied, 403) == "insufficient_scope"
      assert challenge(denied) =~ ~s(scope="mcp:write")

      allowed =
        call_admin_tool(rw_token, "set_feature_flag_user_override", %{
          "name" => "user_override_mcp",
          "user_email" => "  FLAG_USER@example.com ",
          "enabled" => true
        })

      assert allowed["flag"]["user_count"] == 1

      assert [%{"id" => user_id, "email" => "flag_user@example.com", "enabled" => true}] =
               allowed["flag"]["users"]

      assert user_id == user.id
      assert FeatureFlags.enabled?(:user_override_mcp, user)

      flipped =
        call_admin_tool(rw_token, "set_feature_flag_user_override", %{
          "id" => flag.id,
          "user_email" => user.email,
          "enabled" => false
        })

      assert flipped["flag"]["user_count"] == 1

      assert [%{"email" => "flag_user@example.com", "enabled" => false}] =
               flipped["flag"]["users"]

      refute FeatureFlags.enabled?(:user_override_mcp, user)

      removed =
        call_admin_tool(rw_token, "remove_feature_flag_user_override", %{
          "name" => "user_override_mcp",
          "user_email" => user.email
        })

      assert removed["flag"]["user_count"] == 0
      assert removed["flag"]["users"] == []

      for {tool_name, args} <- [
            {"set_feature_flag_user_override",
             %{
               "name" => "user_override_mcp",
               "user_email" => "nobody@example.com",
               "enabled" => true
             }},
            {"set_feature_flag_user_override",
             %{"name" => "user_override_mcp", "user_email" => "   ", "enabled" => true}},
            {"remove_feature_flag_user_override",
             %{"name" => "user_override_mcp", "user_email" => "nobody@example.com"}}
          ] do
        err_conn = post_admin_mcp(build_conn(), rw_token, call(tool_name, 1, args))
        body = json_response(err_conn, 200)
        assert body["result"]["isError"] == true
        assert hd(body["result"]["content"])["text"] =~ "User not found"
      end
    end

    test "group override tools set, flip, remove, handle orphaned keys, and reject unknown groups",
         %{rw_token: rw_token} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "group_override_mcp"})

      added =
        call_admin_tool(rw_token, "set_feature_flag_group_override", %{
          "name" => "group_override_mcp",
          "group_key" => " superadmins ",
          "enabled" => true
        })

      assert added["flag"]["group_count"] == 1

      assert [
               %{
                 "key" => "superadmins",
                 "label" => "Superadmins",
                 "enabled" => true,
                 "registered" => true
               }
             ] = added["flag"]["groups"]

      flipped =
        call_admin_tool(rw_token, "set_feature_flag_group_override", %{
          "id" => flag.id,
          "group_key" => "superadmins",
          "enabled" => false
        })

      assert [%{"key" => "superadmins", "enabled" => false, "registered" => true}] =
               flipped["flag"]["groups"]

      unknown =
        post_admin_mcp(
          build_conn(),
          rw_token,
          call("set_feature_flag_group_override", 1, %{
            "name" => "group_override_mcp",
            "group_key" => "not_a_real_group",
            "enabled" => true
          })
        )

      body = json_response(unknown, 200)
      assert body["result"]["isError"] == true
      assert hd(body["result"]["content"])["text"] =~ "not a registered feature flag group"

      now = DateTime.utc_now(:second)

      Repo.insert_all("feature_flag_groups", [
        %{
          feature_flag_id: Ecto.UUID.dump!(flag.id),
          group_key: "retired_cohort",
          enabled: true,
          inserted_at: now,
          updated_at: now
        }
      ])

      removed_known =
        call_admin_tool(rw_token, "remove_feature_flag_group_override", %{
          "name" => "group_override_mcp",
          "group_key" => "superadmins"
        })

      assert removed_known["flag"]["group_count"] == 1

      assert [
               %{
                 "key" => "retired_cohort",
                 "label" => nil,
                 "enabled" => true,
                 "registered" => false
               }
             ] = removed_known["flag"]["groups"]

      removed_orphan =
        call_admin_tool(rw_token, "remove_feature_flag_group_override", %{
          "name" => "group_override_mcp",
          "group_key" => "retired_cohort"
        })

      assert removed_orphan["flag"]["group_count"] == 0
      assert removed_orphan["flag"]["groups"] == []
    end

    test "set_feature_flag_rollout configures, clears, enforces mcp:write, and validates inputs",
         %{
           read_token: read_token,
           rw_token: rw_token
         } do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "rollout_mcp_flag"})

      denied =
        post_admin_mcp(
          build_conn(),
          read_token,
          call("set_feature_flag_rollout", 1, %{
            "name" => "rollout_mcp_flag",
            "rollout_type" => "accounts",
            "percentage" => 25
          })
        )

      assert error_body(denied, 403) == "insufficient_scope"
      assert challenge(denied) =~ ~s(scope="mcp:write")

      accounts_rollout =
        call_admin_tool(rw_token, "set_feature_flag_rollout", %{
          "name" => "rollout_mcp_flag",
          "rollout_type" => "accounts",
          "percentage" => 25.5
        })

      assert accounts_rollout["flag"]["rollout"] == %{
               "type" => "accounts",
               "basis_points" => 2550,
               "percentage" => 25.5
             }

      cleared =
        call_admin_tool(rw_token, "set_feature_flag_rollout", %{
          "id" => flag.id,
          "rollout_type" => "none"
        })

      assert cleared["flag"]["rollout"] == %{
               "type" => "none",
               "basis_points" => nil,
               "percentage" => nil
             }

      for {args, fragment} <- [
            {%{"name" => "rollout_mcp_flag", "rollout_type" => "accounts", "percentage" => 0},
             "0.01 and 99.99"},
            {%{"name" => "rollout_mcp_flag", "rollout_type" => "accounts", "percentage" => 100},
             "0.01 and 99.99"},
            {%{"name" => "rollout_mcp_flag", "rollout_type" => "accounts", "percentage" => -5},
             "0.01 and 99.99"},
            {%{"name" => "rollout_mcp_flag", "rollout_type" => "users"}, "required"},
            {%{"name" => "rollout_mcp_flag", "rollout_type" => "bogus", "percentage" => 10},
             "rollout_type"}
          ] do
        err_conn =
          post_admin_mcp(build_conn(), rw_token, call("set_feature_flag_rollout", 1, args))

        body = json_response(err_conn, 200)
        assert body["result"]["isError"] == true
        assert hd(body["result"]["content"])["text"] =~ fragment
      end
    end

    test "evaluate_feature_flag supports account_slug, user_email, both (with owner? and rollout score), and neither",
         %{superadmin: superadmin, read_token: read_token, rw_token: rw_token} do
      owner = user_fixture(%{email: "owner_eval@example.com"})
      member = user_fixture(%{email: "member_eval@example.com"})
      account = account_fixture(%{name: "Eval Co", slug: "eval-co"})
      account_user_fixture(owner, account, :owner)
      account_user_fixture(member, account, :member)

      {:ok, flag} = FeatureFlags.create_flag(%{name: "targeting_eval_flag"})

      expected_account_score = Rollout.score("targeting_eval_flag", :account, account.id)
      {bp_pct, bp} = threshold_including_score(expected_account_score)

      call_admin_tool(rw_token, "set_feature_flag_rollout", %{
        "name" => "targeting_eval_flag",
        "rollout_type" => "accounts",
        "percentage" => bp_pct
      })

      call_admin_tool(rw_token, "set_feature_flag_group_override", %{
        "name" => "targeting_eval_flag",
        "group_key" => "account_owners",
        "enabled" => true
      })

      eval_owner =
        call_admin_tool(read_token, "evaluate_feature_flag", %{
          "name" => "targeting_eval_flag",
          "account_slug" => account.slug,
          "user_email" => owner.email
        })

      assert eval_owner == %{
               "flag_name" => "targeting_eval_flag",
               "enabled" => true,
               "reason" => "group:account_owners:true",
               "score" => nil,
               "account_slug" => account.slug,
               "user_email" => owner.email
             }

      eval_member =
        call_admin_tool(read_token, "evaluate_feature_flag", %{
          "name" => "targeting_eval_flag",
          "account_slug" => account.slug,
          "user_email" => member.email
        })

      expected_member_enabled = expected_account_score < bp

      expected_member_reason =
        if expected_member_enabled,
          do: "rollout:accounts:#{bp}",
          else: "rollout_excluded:accounts:#{bp}"

      assert eval_member == %{
               "flag_name" => "targeting_eval_flag",
               "enabled" => expected_member_enabled,
               "reason" => expected_member_reason,
               "score" => expected_account_score,
               "account_slug" => account.slug,
               "user_email" => member.email
             }

      eval_account_only =
        call_admin_tool(read_token, "evaluate_feature_flag", %{
          "id" => flag.id,
          "account_slug" => account.slug
        })

      assert eval_account_only == %{
               "flag_name" => "targeting_eval_flag",
               "enabled" => expected_member_enabled,
               "reason" => expected_member_reason,
               "score" => expected_account_score,
               "account_slug" => account.slug,
               "user_email" => nil
             }

      call_admin_tool(rw_token, "set_feature_flag_group_override", %{
        "name" => "targeting_eval_flag",
        "group_key" => "superadmins",
        "enabled" => true
      })

      eval_superadmin =
        call_admin_tool(read_token, "evaluate_feature_flag", %{
          "name" => "targeting_eval_flag",
          "user_email" => superadmin.email
        })

      assert eval_superadmin == %{
               "flag_name" => "targeting_eval_flag",
               "enabled" => true,
               "reason" => "group:superadmins:true",
               "score" => nil,
               "account_slug" => nil,
               "user_email" => superadmin.email
             }

      call_admin_tool(rw_token, "set_feature_flag_user_override", %{
        "name" => "targeting_eval_flag",
        "user_email" => owner.email,
        "enabled" => false
      })

      eval_user_override =
        call_admin_tool(read_token, "evaluate_feature_flag", %{
          "name" => "targeting_eval_flag",
          "account_slug" => account.slug,
          "user_email" => owner.email
        })

      assert eval_user_override == %{
               "flag_name" => "targeting_eval_flag",
               "enabled" => false,
               "reason" => "user_override:false",
               "score" => nil,
               "account_slug" => account.slug,
               "user_email" => owner.email
             }

      eval_neither =
        call_admin_tool(read_token, "evaluate_feature_flag", %{"name" => "targeting_eval_flag"})

      assert eval_neither == %{
               "flag_name" => "targeting_eval_flag",
               "enabled" => false,
               "reason" => "default",
               "score" => nil,
               "account_slug" => nil,
               "user_email" => nil
             }

      detail = call_admin_tool(read_token, "get_feature_flag", %{"name" => "targeting_eval_flag"})
      flag_detail = detail["flag"]

      assert flag_detail["rollout"] == %{
               "type" => "accounts",
               "basis_points" => bp,
               "percentage" => bp / 100
             }

      assert flag_detail["user_count"] == 1
      assert flag_detail["group_count"] == 2

      assert [%{"id" => owner_id, "email" => "owner_eval@example.com", "enabled" => false}] =
               flag_detail["users"]

      assert owner_id == owner.id

      assert [
               %{
                 "key" => "account_owners",
                 "label" => "Account owners",
                 "enabled" => true,
                 "registered" => true
               },
               %{
                 "key" => "superadmins",
                 "label" => "Superadmins",
                 "enabled" => true,
                 "registered" => true
               }
             ] = flag_detail["groups"]

      call_admin_tool(rw_token, "set_feature_flag_rollout", %{
        "name" => "targeting_eval_flag",
        "rollout_type" => "users",
        "percentage" => 50
      })

      expected_user_score = Rollout.score("targeting_eval_flag", :user, member.id)
      expected_user_enabled = expected_user_score < 5000

      expected_user_reason =
        if expected_user_enabled,
          do: "rollout:users:5000",
          else: "rollout_excluded:users:5000"

      eval_user_rollout =
        call_admin_tool(read_token, "evaluate_feature_flag", %{
          "name" => "targeting_eval_flag",
          "user_email" => member.email
        })

      assert eval_user_rollout == %{
               "flag_name" => "targeting_eval_flag",
               "enabled" => expected_user_enabled,
               "reason" => expected_user_reason,
               "score" => expected_user_score,
               "account_slug" => nil,
               "user_email" => member.email
             }

      call_admin_tool(rw_token, "set_feature_flag_rollout", %{
        "name" => "targeting_eval_flag",
        "rollout_type" => "time",
        "percentage" => 50
      })

      eval_time =
        call_admin_tool(read_token, "evaluate_feature_flag", %{"name" => "targeting_eval_flag"})

      assert eval_time["flag_name"] == "targeting_eval_flag"
      assert is_boolean(eval_time["enabled"])
      assert eval_time["reason"] in ["rollout:time:5000", "rollout_excluded:time:5000"]
      assert eval_time["score"] == nil
      assert eval_time["account_slug"] == nil
      assert eval_time["user_email"] == nil
    end

    test "write tools pass superadmin scope and record GoodBase.Audit entries", %{
      superadmin: superadmin,
      rw_token: rw_token
    } do
      previous = Application.get_env(:goodbase, GoodBase.Audit)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:goodbase, GoodBase.Audit, previous),
          else: Application.delete_env(:goodbase, GoodBase.Audit)
      end)

      Application.put_env(:goodbase, GoodBase.Audit,
        api_key: "sk_test",
        base_url: "https://goodaudit.test",
        req_options: [plug: fn conn -> Plug.Conn.send_resp(conn, 500, "") end]
      )

      account = account_fixture(%{name: "Audited Co", slug: "audited-co"})
      user = user_fixture(%{email: "audited_user@example.com"})

      created =
        call_admin_tool(rw_token, "create_feature_flag", %{
          "name" => "mcp_audited_flag",
          "description" => "v1"
        })

      flag_id = created["flag"]["id"]

      call_admin_tool(rw_token, "update_feature_flag", %{
        "name" => "mcp_audited_flag",
        "description" => "v2"
      })

      call_admin_tool(rw_token, "set_feature_flag_enabled", %{
        "name" => "mcp_audited_flag",
        "enabled" => true
      })

      call_admin_tool(rw_token, "set_feature_flag_rollout", %{
        "name" => "mcp_audited_flag",
        "rollout_type" => "accounts",
        "percentage" => 10
      })

      call_admin_tool(rw_token, "set_feature_flag_account_override", %{
        "name" => "mcp_audited_flag",
        "account_slug" => account.slug,
        "enabled" => false
      })

      call_admin_tool(rw_token, "remove_feature_flag_account", %{
        "name" => "mcp_audited_flag",
        "account_slug" => account.slug
      })

      call_admin_tool(rw_token, "set_feature_flag_user_override", %{
        "name" => "mcp_audited_flag",
        "user_email" => user.email,
        "enabled" => true
      })

      call_admin_tool(rw_token, "remove_feature_flag_user_override", %{
        "name" => "mcp_audited_flag",
        "user_email" => user.email
      })

      call_admin_tool(rw_token, "set_feature_flag_group_override", %{
        "name" => "mcp_audited_flag",
        "group_key" => "superadmins",
        "enabled" => true
      })

      call_admin_tool(rw_token, "remove_feature_flag_group_override", %{
        "name" => "mcp_audited_flag",
        "group_key" => "superadmins"
      })

      audit_entries =
        Repo.all(
          from(r in "runs",
            prefix: "pgflow",
            where: r.flow_slug == "audit_deliver",
            select: r.input
          )
        )
        |> Enum.map(& &1["entry"])
        |> Enum.filter(&(&1["resource_id"] == flag_id))

      actions = Enum.map(audit_entries, & &1["action"])

      assert "feature_flag.created" in actions
      assert "feature_flag.updated" in actions
      assert "feature_flag.toggled" in actions
      assert "feature_flag.rollout_updated" in actions
      assert "feature_flag.account_override_set" in actions
      assert "feature_flag.account_override_cleared" in actions
      assert "feature_flag.user_override_set" in actions
      assert "feature_flag.user_override_cleared" in actions
      assert "feature_flag.group_override_set" in actions
      assert "feature_flag.group_override_cleared" in actions
      assert Enum.all?(audit_entries, &(&1["actor_id"] == superadmin.id))
    end

    test "list_feature_flags includes lifecycle status, metadata, and include_unconfigured filter",
         %{read_token: read_token} do
      with_catalog_sources([CatalogTestSource])

      {:ok, configured} =
        FeatureFlags.create_flag(%{
          name: "catalog_configured_flag",
          description: "DB configured desc",
          enabled: true
        })

      {:ok, past_sunset} = FeatureFlags.create_flag(%{name: "catalog_past_sunset_flag"})

      {:ok, unregistered} =
        FeatureFlags.create_flag(%{name: "adhoc_unregistered_flag", description: "Ad-hoc flag"})

      listed = call_admin_tool(read_token, "list_feature_flags")
      by_name = Map.new(listed["flags"], &{&1["name"], &1})

      assert %{
               "id" => configured_id,
               "name" => "catalog_configured_flag",
               "description" => "DB configured desc",
               "enabled" => true,
               "status" => "configured",
               "owner" => "billing",
               "sunset_on" => "2099-12-31",
               "source" => "Billing"
             } = by_name["catalog_configured_flag"]

      assert configured_id == configured.id

      assert %{
               "id" => past_sunset_id,
               "status" => "past_sunset",
               "owner" => "ops",
               "sunset_on" => "2020-01-15",
               "source" => "Billing"
             } = by_name["catalog_past_sunset_flag"]

      assert past_sunset_id == past_sunset.id

      assert by_name["catalog_unconfigured_flag"] == %{
               "id" => nil,
               "name" => "catalog_unconfigured_flag",
               "description" => "Declared in catalog only.",
               "enabled" => false,
               "rollout" => %{
                 "type" => "none",
                 "basis_points" => nil,
                 "percentage" => nil
               },
               "account_count" => 0,
               "account_allow_count" => 0,
               "account_deny_count" => 0,
               "user_count" => 0,
               "group_count" => 0,
               "inserted_at" => nil,
               "updated_at" => nil,
               "status" => "unconfigured",
               "owner" => "growth",
               "sunset_on" => nil,
               "source" => "Billing"
             }

      assert %{
               "id" => nil,
               "name" => "catalog_unconfigured_past_sunset_flag",
               "description" => "Declared in catalog only and already past sunset.",
               "enabled" => false,
               "status" => "past_sunset",
               "owner" => "ops",
               "sunset_on" => "2020-01-15",
               "source" => "Billing"
             } = by_name["catalog_unconfigured_past_sunset_flag"]

      assert %{
               "id" => unregistered_id,
               "status" => "unregistered",
               "owner" => nil,
               "sunset_on" => nil,
               "source" => nil
             } = by_name["adhoc_unregistered_flag"]

      assert unregistered_id == unregistered.id

      included =
        call_admin_tool(read_token, "list_feature_flags", %{"include_unconfigured" => true})

      included_names = Enum.map(included["flags"], & &1["name"])
      assert "catalog_unconfigured_flag" in included_names
      assert "catalog_unconfigured_past_sunset_flag" in included_names

      filtered =
        call_admin_tool(read_token, "list_feature_flags", %{"include_unconfigured" => false})

      filtered_names = Enum.map(filtered["flags"], & &1["name"])

      assert "catalog_configured_flag" in filtered_names
      assert "catalog_past_sunset_flag" in filtered_names
      assert "adhoc_unregistered_flag" in filtered_names
      refute "catalog_unconfigured_flag" in filtered_names
      refute "catalog_unconfigured_past_sunset_flag" in filtered_names
    end

    test "create_feature_flag inherits catalog description unless explicitly provided", %{
      rw_token: rw_token
    } do
      with_catalog_sources([CatalogTestSource])

      omitted =
        call_admin_tool(rw_token, "create_feature_flag", %{
          "name" => "catalog_unconfigured_flag"
        })

      assert omitted["flag"]["description"] == "Declared in catalog only."

      blank =
        call_admin_tool(rw_token, "create_feature_flag", %{
          "name" => "catalog_past_sunset_flag",
          "description" => "   "
        })

      assert blank["flag"]["description"] == "Past sunset catalog flag."

      explicit =
        call_admin_tool(rw_token, "create_feature_flag", %{
          "name" => "catalog_configured_flag",
          "description" => "Explicit override"
        })

      assert explicit["flag"]["description"] == "Explicit override"
    end
  end

  describe "GoodBase.MCP.AdminTools.Users" do
    setup do
      put_admin_mcp_server(GoodBase.MCP.DefaultAdminServer)
      superadmin = superadmin_fixture()
      read_token = admin_access_token(superadmin, scope: "mcp:read")
      %{superadmin: superadmin, read_token: read_token}
    end

    test "list_users searches by email safely and omits password fields", %{
      superadmin: superadmin,
      read_token: read_token
    } do
      alice = user_fixture(%{email: "alice_target@example.com"})
      _bob = user_fixture(%{email: "bob_other@example.com"})
      account = account_fixture(%{name: "Acme", slug: "acme-users-test"})
      account_user_fixture(alice, account, :owner)

      filtered = call_admin_tool(read_token, "list_users", %{"query" => "ALICE_TARGET"})
      assert [row] = filtered["users"]
      assert row["id"] == alice.id
      assert row["email"] == "alice_target@example.com"
      assert row["account_count"] == 1
      assert row["superadmin"] == false
      assert row["confirmed"] == true
      assert is_binary(row["confirmed_at"])
      assert is_binary(row["inserted_at"])
      refute Map.has_key?(row, "hashed_password")
      refute Map.has_key?(row, "password")

      literal = call_admin_tool(read_token, "list_users", %{"query" => "%"})
      assert literal["users"] == []

      nul = call_admin_tool(read_token, "list_users", %{"query" => "alice\0_target"})
      assert [%{"id" => id}] = nul["users"]
      assert id == alice.id

      all = call_admin_tool(read_token, "list_users", %{"limit" => 50})
      ids = Enum.map(all["users"], & &1["id"])
      assert alice.id in ids
      assert superadmin.id in ids
    end

    test "get_user fetches by id or email with memberships and roles", %{read_token: read_token} do
      user = user_fixture(%{email: "member_inspect@example.com"})
      active_acct = account_fixture(%{name: "Active Org", slug: "active-org"})

      suspended_acct =
        account_fixture(%{name: "Suspended Org", slug: "suspended-org", status: :suspended})

      account_user_fixture(user, active_acct, :owner)
      account_user_fixture(user, suspended_acct, :member)

      by_id = call_admin_tool(read_token, "get_user", %{"id" => user.id})
      assert by_id["user"]["id"] == user.id
      assert by_id["user"]["email"] == "member_inspect@example.com"
      assert by_id["user"]["account_count"] == 2
      refute Map.has_key?(by_id["user"], "hashed_password")
      refute Map.has_key?(by_id["user"], "password")

      assert [
               %{
                 "account_slug" => "active-org",
                 "account_status" => "active",
                 "roles" => [%{"template_key" => "owner"}]
               },
               %{
                 "account_slug" => "suspended-org",
                 "account_status" => "suspended",
                 "roles" => [%{"template_key" => "member"}]
               }
             ] = by_id["user"]["memberships"]

      by_email =
        call_admin_tool(read_token, "get_user", %{"email" => "  MEMBER_INSPECT@example.com "})

      assert by_email["user"]["id"] == user.id
      assert by_email["user"]["account_count"] == 2

      for {args, fragment} <- [
            {%{}, "Provide id or email"},
            {%{"id" => user.id, "email" => user.email}, "not both"},
            {%{"id" => "not-a-uuid"}, "User not found"},
            {%{"id" => Ecto.UUID.generate()}, "User not found"},
            {%{"email" => "missing@example.com"}, "User not found"},
            {%{"email" => "bad\0@example.com"}, "User not found"}
          ] do
        err_conn = post_admin_mcp(build_conn(), read_token, call("get_user", 1, args))
        body = json_response(err_conn, 200)
        assert body["result"]["isError"] == true
        assert hd(body["result"]["content"])["text"] =~ fragment
      end
    end
  end
end
