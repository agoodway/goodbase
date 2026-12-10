defmodule GoodBaseWeb.Webhooks.Inbound.AccountApiTest do
  use GoodBase.WebhooksWebCase

  import GoodBase.InboundWebhooksFixtures
  import GoodBase.WebhooksWebCase, only: [api_token: 3]
  import OpenApiSpex.TestAssertions

  alias GoodBase.{Accounts, Authorization, Repo}
  alias GoodBase.Webhooks.Inbound.{Attempt, Endpoint, ProcessJob}
  alias GoodBase.Webhooks.Signature
  alias GoodBaseWeb.{ApiAccess, ApiSpec}

  defmodule UnannotatedApiHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "unannotated_api",
      name: "Unannotated API"

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule InstallOnlyApiHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "install_only_api",
      name: "Install Only API",
      scope: :installation

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule AccountOnlyApiHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "account_only_api",
      name: "Account Only API",
      scope: :account

    @impl true
    def handle_event(%{event_type: "acct:ok"}), do: :ok
    def handle_event(_event), do: :ignore
  end

  defmodule WithdrawnApiHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "account_only_api",
      name: "Account Only API (Withdrawn)",
      scope: :installation

    @impl true
    def handle_event(_event), do: :ok
  end

  @manage ["inbound_webhooks:view", "inbound_webhooks:manage"]
  @view ["inbound_webhooks:view"]
  @rw ["api:read", "api:write"]

  setup do
    prev_handlers = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
    prev_plug = Application.get_env(:goodbase_web, :webhook_receiver_plug)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [
        GoodBase.Webhooks.Inbound.Example,
        UnannotatedApiHandler,
        InstallOnlyApiHandler,
        AccountOnlyApiHandler
      ]
    )

    Application.put_env(:goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug)

    on_exit(fn ->
      case prev_handlers do
        nil -> Application.delete_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
        val -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, val)
      end

      case prev_plug do
        nil -> Application.delete_env(:goodbase_web, :webhook_receiver_plug)
        val -> Application.put_env(:goodbase_web, :webhook_receiver_plug, val)
      end
    end)

    account_a = account_fixture()
    account_b = account_fixture()
    superadmin = superadmin_fixture()
    sa_au = account_user_fixture(superadmin, account_a, :owner)

    {:ok, {_, sa_token}} =
      Accounts.create_api_key(sa_au, %{name: "SA", scopes: @rw})

    %{
      account_a: account_a,
      account_b: account_b,
      sa_token: sa_token,
      token_a: api_token(account_a, @manage, @rw),
      token_b: api_token(account_b, @manage, @rw),
      viewer_token_a: api_token(account_a, @view, @rw),
      read_only_token_a: api_token(account_a, @manage, ["api:read"]),
      write_only_token_a: api_token(account_a, @manage, ["api:write"]),
      outbound_only_token_a: api_token(account_a, ["webhooks:view", "webhooks:manage"], @rw),
      spec: ApiSpec.spec()
    }
  end

  defp api(conn, token) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
  end

  defp deliver_signed(endpoint, id, body, secret \\ nil) do
    ts = DateTime.to_unix(DateTime.utc_now())
    sig = Signature.header([secret || endpoint.secret], id, ts, body)

    build_conn()
    |> put_req_header("content-type", "application/json")
    |> put_req_header("webhook-id", id)
    |> put_req_header("webhook-timestamp", Integer.to_string(ts))
    |> put_req_header("webhook-signature", sig)
    |> post("/webhooks/in/#{endpoint.token}", body)
  end

  test "OpenAPI spec includes all 11 account operations with access rules and validates routes",
       %{
         spec: spec
       } do
    assert ApiAccess.validate_routes() == :ok

    acct_ops =
      for {path, item} <- spec.paths,
          String.starts_with?(path, "/api/v1/inbound-webhooks"),
          method <- [:get, :post, :patch, :delete],
          op = Map.get(item, method),
          op != nil,
          do: {method, path, op}

    assert length(acct_ops) == 11
    assert Enum.all?(acct_ops, fn {_, _, op} -> op.tags == ["Inbound Webhooks"] end)

    {_, _, secret_op} =
      Enum.find(
        acct_ops,
        &match?({:get, "/api/v1/inbound-webhooks/endpoints/{id}/secret", _}, &1)
      )

    assert secret_op.extensions["x-access"] == %{
             "scope" => "api:write",
             "permission" => "inbound_webhooks:manage"
           }

    {_, _, handlers_op} =
      Enum.find(acct_ops, &match?({:get, "/api/v1/inbound-webhooks/handlers", _}, &1))

    assert handlers_op.extensions["x-access"] == %{
             "scope" => "api:read",
             "permission" => "inbound_webhooks:view"
           }
  end

  test "end-to-end lifecycle: create, deliver, process, inspect, rotate, replay, delete", %{
    account_a: account_a,
    account_b: account_b,
    token_a: token_a,
    spec: spec
  } do
    # Handler catalog returns only account-eligible handlers.
    handlers =
      build_conn()
      |> api(token_a)
      |> get("/api/v1/inbound-webhooks/handlers")
      |> json_response(200)

    assert_schema(handlers, "InboundWebhookHandlerListResponse", spec)
    keys = Enum.map(handlers["data"], & &1["key"])
    assert "account_only_api" in keys
    assert "example" in keys
    refute "unannotated_api" in keys
    refute "install_only_api" in keys

    # Create endpoint (attempting to assign account_b is ignored).
    created =
      build_conn()
      |> api(token_a)
      |> post("/api/v1/inbound-webhooks/endpoints", %{
        "name" => "Billing Hook",
        "handler" => "account_only_api",
        "account_id" => account_b.id
      })
      |> json_response(201)

    assert_schema(created, "InboundWebhookEndpointCreatedResponse", spec)
    id = created["data"]["id"]
    secret = created["data"]["secret"]
    assert created["data"]["url"] =~ "/webhooks/in/whin_"
    ep = Repo.get!(Endpoint, id)
    assert ep.account_id == account_a.id

    # Ordinary list & detail responses omit secret.
    listed =
      build_conn()
      |> api(token_a)
      |> get("/api/v1/inbound-webhooks/endpoints")
      |> json_response(200)

    assert_schema(listed, "InboundWebhookEndpointListResponse", spec)
    refute Jason.encode!(listed) =~ secret

    shown =
      build_conn()
      |> api(token_a)
      |> get("/api/v1/inbound-webhooks/endpoints/#{id}")
      |> json_response(200)

    assert_schema(shown, "InboundWebhookEndpointResponse", spec)
    refute Jason.encode!(shown) =~ secret

    # Deliver verified event, process it, inspect attempts.
    body = ~s|{"type":"acct:ok","data":{"n":1}}|

    %{"id" => event_id, "status" => "accepted"} =
      deliver_signed(ep, "msg_e2e", body) |> json_response(200)

    assert %{"status" => "duplicate"} = deliver_signed(ep, "msg_e2e", body) |> json_response(200)

    # Invalid signature produces no inbox event.
    assert build_conn()
           |> put_req_header("content-type", "application/json")
           |> put_req_header("webhook-id", "msg_bad")
           |> put_req_header(
             "webhook-timestamp",
             Integer.to_string(DateTime.to_unix(DateTime.utc_now()))
           )
           |> put_req_header("webhook-signature", "v1,bad")
           |> post("/webhooks/in/#{ep.token}", body)
           |> json_response(401)

    assert ProcessJob.run(%{"ids" => [event_id]}) == %{"processed" => 1}

    detail =
      build_conn()
      |> api(token_a)
      |> get("/api/v1/inbound-webhooks/events/#{event_id}")
      |> json_response(200)

    assert_schema(detail, "InboundWebhookEventResponse", spec)
    assert detail["data"]["status"] == "processed"
    assert length(detail["data"]["attempts"]) == 1
    assert hd(detail["data"]["attempts"])["manual"] == false

    # Rotate secret and verify overlap works.
    rotated =
      build_conn()
      |> api(token_a)
      |> post("/api/v1/inbound-webhooks/endpoints/#{id}/secret/rotate", %{"overlap_hours" => 12})
      |> json_response(200)

    assert_schema(rotated, "WebhookSecretResponse", spec)
    new_secret = rotated["data"]["secret"]
    assert new_secret != secret
    assert rotated["data"]["previous_secret"] == secret

    assert %{"status" => "accepted"} =
             deliver_signed(ep, "msg_new_sec", body, new_secret) |> json_response(200)

    assert %{"status" => "accepted"} =
             deliver_signed(ep, "msg_old_sec", body, secret) |> json_response(200)

    # Replay queues a manual attempt and records it in history.
    replayed =
      build_conn()
      |> api(token_a)
      |> post("/api/v1/inbound-webhooks/events/#{event_id}/replay", %{})
      |> json_response(202)

    assert_schema(replayed, "InboundWebhookEvent", spec)
    assert ProcessJob.run(%{"ids" => [event_id], "manual" => true}) == %{"processed" => 1}

    detail2 =
      build_conn()
      |> api(token_a)
      |> get("/api/v1/inbound-webhooks/events/#{event_id}")
      |> json_response(200)

    assert [%{}, %{"manual" => true, "outcome" => "processed"}] = detail2["data"]["attempts"]

    # Update (trying to transfer account_id is ignored).
    updated =
      build_conn()
      |> api(token_a)
      |> patch("/api/v1/inbound-webhooks/endpoints/#{id}", %{
        "name" => "Updated Name",
        "account_id" => account_b.id,
        "enabled" => false
      })
      |> json_response(200)

    assert_schema(updated, "InboundWebhookEndpointResponse", spec)
    assert updated["data"]["name"] == "Updated Name"
    assert updated["data"]["enabled"] == false
    assert Repo.get!(Endpoint, id).account_id == account_a.id

    # Delete.
    assert build_conn()
           |> api(token_a)
           |> delete("/api/v1/inbound-webhooks/endpoints/#{id}")
           |> response(204)

    assert build_conn()
           |> api(token_a)
           |> get("/api/v1/inbound-webhooks/endpoints/#{id}")
           |> json_response(404)
  end

  test "enforces handler scope eligibility and withdrawn handler behavior on both APIs", %{
    token_a: token_a,
    sa_token: sa_token
  } do
    # Account API rejects unannotated and :installation handlers.
    for key <- ["unannotated_api", "install_only_api"] do
      resp =
        build_conn()
        |> api(token_a)
        |> post("/api/v1/inbound-webhooks/endpoints", %{"name" => "Bad", "handler" => key})
        |> json_response(422)

      assert resp["errors"]["handler"]
    end

    # Admin API hides and rejects :account-only handler.
    sa_handlers =
      build_conn()
      |> api(sa_token)
      |> get("/api/v1/admin/inbound-webhooks/handlers")
      |> json_response(200)

    refute Enum.any?(sa_handlers["data"], &(&1["key"] == "account_only_api"))

    resp =
      build_conn()
      |> api(sa_token)
      |> post("/api/v1/admin/inbound-webhooks/endpoints", %{
        "name" => "Bad SA",
        "handler" => "account_only_api"
      })
      |> json_response(422)

    assert resp["errors"]["handler"]

    # Withdrawn account handler: endpoint remains readable & deletable, replay returns 409.
    %{"data" => %{"id" => ep_id}} =
      build_conn()
      |> api(token_a)
      |> post("/api/v1/inbound-webhooks/endpoints", %{
        "name" => "Soon Withdrawn",
        "handler" => "account_only_api"
      })
      |> json_response(201)

    ep = Repo.get!(Endpoint, ep_id)
    ev = inbound_event_fixture(ep)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [WithdrawnApiHandler]
    )

    assert build_conn()
           |> api(token_a)
           |> get("/api/v1/inbound-webhooks/endpoints/#{ep_id}")
           |> json_response(200)

    assert build_conn()
           |> api(token_a)
           |> post("/api/v1/inbound-webhooks/events/#{ev.id}/replay", %{})
           |> json_response(409)

    assert build_conn()
           |> api(token_a)
           |> delete("/api/v1/inbound-webhooks/endpoints/#{ep_id}")
           |> response(204)
  end

  test "isolates accounts A, B, and installation-wide records across API endpoints", %{
    account_a: account_a,
    account_b: account_b,
    token_a: token_a,
    sa_token: sa_token
  } do
    ep_a = inbound_endpoint_fixture(account_id: account_a.id, handler: "example", name: "A")
    ep_b = inbound_endpoint_fixture(account_id: account_b.id, handler: "example", name: "B")
    ep_inst = inbound_endpoint_fixture(account_id: nil, handler: "example", name: "Inst")

    ev_a = inbound_event_fixture(ep_a, status: :failed)
    ev_b = inbound_event_fixture(ep_b, status: :failed)
    ev_inst = inbound_event_fixture(ep_inst, status: :failed)

    # Lists and filters for A return only A.
    listed =
      build_conn()
      |> api(token_a)
      |> get("/api/v1/inbound-webhooks/endpoints")
      |> json_response(200)

    assert Enum.map(listed["data"], & &1["id"]) == [ep_a.id]

    events =
      build_conn()
      |> api(token_a)
      |> get("/api/v1/inbound-webhooks/events")
      |> json_response(200)

    assert Enum.map(events["data"], & &1["id"]) == [ev_a.id]

    for foreign_ep <- [ep_b, ep_inst] do
      assert %{"data" => []} =
               build_conn()
               |> api(token_a)
               |> get("/api/v1/inbound-webhooks/events?endpoint_id=#{foreign_ep.id}")
               |> json_response(200)
    end

    for foreign_ev <- [ev_b, ev_inst] do
      assert %{"data" => []} =
               build_conn()
               |> api(token_a)
               |> get("/api/v1/inbound-webhooks/events?after=#{foreign_ev.id}")
               |> json_response(200)
    end

    # Direct access to B's or installation's IDs returns 404 with no side effects.
    for {foreign_ep, foreign_ev} <- [{ep_b, ev_b}, {ep_inst, ev_inst}] do
      assert build_conn()
             |> api(token_a)
             |> get("/api/v1/inbound-webhooks/endpoints/#{foreign_ep.id}")
             |> json_response(404)

      assert build_conn()
             |> api(token_a)
             |> patch("/api/v1/inbound-webhooks/endpoints/#{foreign_ep.id}", %{"name" => "Nope"})
             |> json_response(404)

      assert build_conn()
             |> api(token_a)
             |> delete("/api/v1/inbound-webhooks/endpoints/#{foreign_ep.id}")
             |> json_response(404)

      assert build_conn()
             |> api(token_a)
             |> get("/api/v1/inbound-webhooks/endpoints/#{foreign_ep.id}/secret")
             |> json_response(404)

      assert build_conn()
             |> api(token_a)
             |> post("/api/v1/inbound-webhooks/endpoints/#{foreign_ep.id}/secret/rotate", %{})
             |> json_response(404)

      assert build_conn()
             |> api(token_a)
             |> get("/api/v1/inbound-webhooks/events/#{foreign_ev.id}")
             |> json_response(404)

      assert build_conn()
             |> api(token_a)
             |> post("/api/v1/inbound-webhooks/events/#{foreign_ev.id}/replay", %{})
             |> json_response(404)

      assert Repo.get!(Endpoint, foreign_ep.id).name == foreign_ep.name
    end

    # Admin API still lists only installation-wide records.
    sa_eps =
      build_conn()
      |> api(sa_token)
      |> get("/api/v1/admin/inbound-webhooks/endpoints")
      |> json_response(200)

    assert Enum.map(sa_eps["data"], & &1["id"]) == [ep_inst.id]

    sa_evs =
      build_conn()
      |> api(sa_token)
      |> get("/api/v1/admin/inbound-webhooks/events")
      |> json_response(200)

    assert Enum.map(sa_evs["data"], & &1["id"]) == [ev_inst.id]
  end

  test "enforces view-only permissions, API scopes, outbound separation, and revoked permissions",
       %{
         account_a: account_a,
         viewer_token_a: viewer_token,
         read_only_token_a: read_only_token,
         write_only_token_a: write_only_token,
         outbound_only_token_a: outbound_only_token
       } do
    ep = inbound_endpoint_fixture(account_id: account_a.id, handler: "example")
    ev = inbound_event_fixture(ep)

    Repo.insert!(%Attempt{
      event_id: ev.id,
      attempted_at: DateTime.utc_now(),
      outcome: :processed,
      duration_ms: 4
    })

    # View-only member can read handlers, endpoints, and events, but not mutate/reveal/rotate/replay.
    assert build_conn()
           |> api(viewer_token)
           |> get("/api/v1/inbound-webhooks/handlers")
           |> json_response(200)

    assert build_conn()
           |> api(viewer_token)
           |> get("/api/v1/inbound-webhooks/endpoints")
           |> json_response(200)

    assert build_conn()
           |> api(viewer_token)
           |> get("/api/v1/inbound-webhooks/events/#{ev.id}")
           |> json_response(200)

    for {method, path, body} <- [
          {:post, "/api/v1/inbound-webhooks/endpoints", %{"name" => "X", "handler" => "example"}},
          {:patch, "/api/v1/inbound-webhooks/endpoints/#{ep.id}", %{"name" => "Y"}},
          {:delete, "/api/v1/inbound-webhooks/endpoints/#{ep.id}", %{}},
          {:get, "/api/v1/inbound-webhooks/endpoints/#{ep.id}/secret", %{}},
          {:post, "/api/v1/inbound-webhooks/endpoints/#{ep.id}/secret/rotate", %{}},
          {:post, "/api/v1/inbound-webhooks/events/#{ev.id}/replay", %{}}
        ] do
      assert build_conn()
             |> api(viewer_token)
             |> dispatch(@endpoint, method, path, body)
             |> json_response(403),
             "#{method} #{path}"
    end

    # Read-only key cannot reveal secret (GET requires api:write) or mutate.
    secret_resp =
      build_conn()
      |> api(read_only_token)
      |> get("/api/v1/inbound-webhooks/endpoints/#{ep.id}/secret")

    assert json_response(secret_resp, 403)
    assert [www_auth] = get_resp_header(secret_resp, "www-authenticate")
    assert www_auth =~ "insufficient_scope"
    assert www_auth =~ "api:write"

    # Write-only key cannot read.
    read_resp =
      build_conn()
      |> api(write_only_token)
      |> get("/api/v1/inbound-webhooks/endpoints")

    assert json_response(read_resp, 403)
    assert [www_auth2] = get_resp_header(read_resp, "www-authenticate")
    assert www_auth2 =~ "api:read"

    # Outbound-only grants are denied everywhere.
    assert build_conn()
           |> api(outbound_only_token)
           |> get("/api/v1/inbound-webhooks/handlers")
           |> json_response(403)

    assert build_conn()
           |> api(outbound_only_token)
           |> get("/api/v1/inbound-webhooks/endpoints")
           |> json_response(403)

    assert build_conn()
           |> api(outbound_only_token)
           |> get("/api/v1/inbound-webhooks/events")
           |> json_response(403)

    # Revoking permission denies existing key immediately.
    owner = user_fixture()
    account_user_fixture(owner, account_a, :owner)
    owner_scope = GoodBase.AuthorizationFixtures.account_scope_fixture(owner, account_a)

    rev_user = user_fixture()
    rev_au = account_user_fixture(rev_user, account_a, nil)

    role =
      GoodBase.AuthorizationFixtures.role_fixture(account_a,
        permissions: ["api_keys:use", "inbound_webhooks:view", "inbound_webhooks:manage"]
      )

    :ok = GoodBase.AuthorizationFixtures.assign_role(rev_au, role)
    {:ok, {_, rev_token}} = Accounts.create_api_key(rev_au, %{name: "Rev", scopes: @rw})

    assert build_conn()
           |> api(rev_token)
           |> get("/api/v1/inbound-webhooks/endpoints")
           |> json_response(200)

    {:ok, _} = Authorization.update_role(owner_scope, role.id, %{permissions: ["api_keys:use"]})

    assert build_conn()
           |> api(rev_token)
           |> get("/api/v1/inbound-webhooks/endpoints")
           |> json_response(403)
  end
end
