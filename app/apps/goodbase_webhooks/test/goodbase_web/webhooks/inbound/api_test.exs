defmodule GoodBaseWeb.Webhooks.Inbound.ApiTest do
  use GoodBase.WebhooksWebCase

  import Ecto.Query
  import GoodBase.InboundWebhooksFixtures
  import OpenApiSpex.TestAssertions

  alias GoodBase.{Accounts, Repo}
  alias GoodBase.Webhooks.Inbound.{Attempt, Endpoint}
  alias GoodBaseWeb.{ApiAccess, ApiSpec}

  setup do
    account = account_fixture()
    superadmin = superadmin_fixture()
    superadmin_au = account_user_fixture(superadmin, account, :owner)
    owner = user_fixture()
    owner_au = account_user_fixture(owner, account, :owner)

    {:ok, {_, read_token}} =
      Accounts.create_api_key(superadmin_au, %{name: "SA Read", scopes: ["api:read"]})

    {:ok, {_, write_token}} =
      Accounts.create_api_key(superadmin_au, %{
        name: "SA Write",
        scopes: ["api:read", "api:write"]
      })

    {:ok, {_, owner_token}} =
      Accounts.create_api_key(owner_au, %{name: "Owner", scopes: ["api:read", "api:write"]})

    %{
      read_token: read_token,
      write_token: write_token,
      owner_token: owner_token,
      spec: ApiSpec.spec()
    }
  end

  defp api(conn, token) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
  end

  test "enforces superadmin and scope rules across routes", %{
    conn: conn,
    read_token: read_token,
    owner_token: owner_token
  } do
    ep = inbound_endpoint_fixture()
    ev = inbound_event_fixture(ep)

    # Non-superadmin account owner gets 403 everywhere.
    assert conn
           |> api(owner_token)
           |> get("/api/v1/admin/inbound-webhooks/handlers")
           |> json_response(403)

    assert build_conn()
           |> api(owner_token)
           |> get("/api/v1/admin/inbound-webhooks/endpoints")
           |> json_response(403)

    assert build_conn()
           |> api(owner_token)
           |> post("/api/v1/admin/inbound-webhooks/endpoints", %{name: "X", handler: "example"})
           |> json_response(403)

    assert build_conn()
           |> api(owner_token)
           |> get("/api/v1/admin/inbound-webhooks/events")
           |> json_response(403)

    # Superadmin read-only key cannot mutate or reveal secrets.
    assert build_conn()
           |> api(read_token)
           |> get("/api/v1/admin/inbound-webhooks/handlers")
           |> json_response(200)

    assert build_conn()
           |> api(read_token)
           |> post("/api/v1/admin/inbound-webhooks/endpoints", %{name: "X", handler: "example"})
           |> json_response(403)

    assert build_conn()
           |> api(read_token)
           |> get("/api/v1/admin/inbound-webhooks/endpoints/#{ep.id}/secret")
           |> json_response(403)

    assert build_conn()
           |> api(read_token)
           |> post("/api/v1/admin/inbound-webhooks/endpoints/#{ep.id}/secret/rotate", %{})
           |> json_response(403)

    assert build_conn()
           |> api(read_token)
           |> post("/api/v1/admin/inbound-webhooks/events/#{ev.id}/replay", %{})
           |> json_response(403)
  end

  test "full CRUD, secret reveal/rotate, events pagination, replay, and OpenAPI schemas", %{
    conn: conn,
    write_token: write_token,
    spec: spec
  } do
    assert ApiAccess.validate_routes() == :ok

    inbound_ops =
      for {path, item} <- spec.paths,
          String.starts_with?(path, "/api/v1/admin/inbound-webhooks"),
          method <- [:get, :post, :patch, :delete],
          op = Map.get(item, method),
          op != nil,
          do: {method, path, op}

    assert length(inbound_ops) == 11
    assert Enum.all?(inbound_ops, fn {_, _, op} -> op.tags == ["Inbound Webhooks"] end)

    assert Enum.all?(inbound_ops, fn {_, _, op} ->
             op.extensions["x-access"]["superadmin"] == true
           end)

    # List handlers
    handlers =
      conn
      |> api(write_token)
      |> get("/api/v1/admin/inbound-webhooks/handlers")
      |> json_response(200)

    assert_schema(handlers, "InboundWebhookHandlerListResponse", spec)
    assert Enum.any?(handlers["data"], &(&1["key"] == "example"))

    # Create endpoint (generated secret)
    created =
      build_conn()
      |> api(write_token)
      |> post("/api/v1/admin/inbound-webhooks/endpoints", %{
        "name" => "API Receiver",
        "handler" => "example"
      })
      |> json_response(201)

    assert_schema(created, "InboundWebhookEndpointCreatedResponse", spec)
    id = created["data"]["id"]
    secret = created["data"]["secret"]
    assert created["data"]["url"] =~ "/webhooks/in/whin_"

    # List and Show never include secret
    listed =
      build_conn()
      |> api(write_token)
      |> get("/api/v1/admin/inbound-webhooks/endpoints")
      |> json_response(200)

    assert_schema(listed, "InboundWebhookEndpointListResponse", spec)
    refute Jason.encode!(listed) =~ secret

    shown =
      build_conn()
      |> api(write_token)
      |> get("/api/v1/admin/inbound-webhooks/endpoints/#{id}")
      |> json_response(200)

    assert_schema(shown, "InboundWebhookEndpointResponse", spec)
    refute Jason.encode!(shown) =~ secret

    # Update endpoint
    updated =
      build_conn()
      |> api(write_token)
      |> patch("/api/v1/admin/inbound-webhooks/endpoints/#{id}", %{
        "name" => "Renamed API",
        "enabled" => false
      })
      |> json_response(200)

    assert_schema(updated, "InboundWebhookEndpointResponse", spec)
    assert updated["data"]["name"] == "Renamed API"
    assert updated["data"]["enabled"] == false

    # Reveal & Rotate secret (with pasted secret and overlap_hours)
    revealed =
      build_conn()
      |> api(write_token)
      |> get("/api/v1/admin/inbound-webhooks/endpoints/#{id}/secret")
      |> json_response(200)

    assert_schema(revealed, "WebhookSecretResponse", spec)
    assert revealed["data"]["secret"] == secret

    pasted = Endpoint.new_secret(:standard_webhooks)

    rotated =
      build_conn()
      |> api(write_token)
      |> post("/api/v1/admin/inbound-webhooks/endpoints/#{id}/secret/rotate", %{
        "secret" => pasted,
        "overlap_hours" => 12
      })
      |> json_response(200)

    assert_schema(rotated, "WebhookSecretResponse", spec)
    assert rotated["data"]["secret"] == pasted
    assert rotated["data"]["previous_secret"] == secret

    # Events list, pagination, detail, replay
    ep = Repo.get!(Endpoint, id)
    t1 = DateTime.add(DateTime.utc_now(), -30)
    t2 = DateTime.add(DateTime.utc_now(), -20)
    t3 = DateTime.add(DateTime.utc_now(), -10)
    e1 = inbound_event_fixture(ep, received_at: t1, status: :processed)
    e2 = inbound_event_fixture(ep, received_at: t2, status: :failed, last_error: "oops")
    _e3 = inbound_event_fixture(ep, received_at: t3, status: :failed)

    Repo.insert!(%Attempt{
      event_id: e2.id,
      attempted_at: DateTime.utc_now(),
      outcome: :failed,
      duration_ms: 5,
      error: "oops"
    })

    page1 =
      build_conn()
      |> api(write_token)
      |> get("/api/v1/admin/inbound-webhooks/events?endpoint_id=#{id}&limit=2")
      |> json_response(200)

    assert_schema(page1, "InboundWebhookEventListResponse", spec)
    assert length(page1["data"]) == 2
    assert is_binary(page1["next_after"])

    page2 =
      build_conn()
      |> api(write_token)
      |> get(
        "/api/v1/admin/inbound-webhooks/events?endpoint_id=#{id}&limit=2&after=#{page1["next_after"]}"
      )
      |> json_response(200)

    assert_schema(page2, "InboundWebhookEventListResponse", spec)
    assert Enum.map(page2["data"], & &1["id"]) == [e1.id]
    assert page2["next_after"] == nil

    detail =
      build_conn()
      |> api(write_token)
      |> get("/api/v1/admin/inbound-webhooks/events/#{e2.id}")
      |> json_response(200)

    assert_schema(detail, "InboundWebhookEventResponse", spec)
    assert length(detail["data"]["attempts"]) == 1

    before =
      Repo.aggregate(
        from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
        :count
      )

    replayed =
      build_conn()
      |> api(write_token)
      |> post("/api/v1/admin/inbound-webhooks/events/#{e2.id}/replay", %{})
      |> json_response(202)

    assert_schema(replayed, "InboundWebhookEvent", spec)

    assert Repo.aggregate(
             from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
             :count
           ) == before + 1

    # Delete endpoint
    assert build_conn()
           |> api(write_token)
           |> delete("/api/v1/admin/inbound-webhooks/endpoints/#{id}")
           |> response(204)

    assert build_conn()
           |> api(write_token)
           |> get("/api/v1/admin/inbound-webhooks/endpoints/#{id}")
           |> json_response(404)
  end
end
