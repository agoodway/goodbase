defmodule GoodBaseWeb.Webhooks.ApiTest do
  use GoodBase.WebhooksWebCase

  import GoodBase.WebhooksWebCase, only: [api: 2, member_token: 3]

  alias GoodBase.{Repo, ServiceAccounts, TestEnv, Webhooks}
  alias GoodBase.Webhooks.{Delivery, Endpoint}
  alias GoodBaseWeb.ApiSpec

  @manage ["webhooks:view", "webhooks:manage"]
  @rw ["api:read", "api:write"]
  @url "https://93.184.215.14/hook"
  @forbidden %{"errors" => %{"detail" => "Forbidden - insufficient permissions"}}

  setup %{conn: conn} do
    account = account_fixture()
    %{conn: conn, account: account, token: member_token(account, @manage, @rw)}
  end

  defp assert_schema(body, name),
    do: OpenApiSpex.TestAssertions.assert_schema(body, name, ApiSpec.spec())

  defp create(ctx, attrs \\ %{}) do
    body =
      ctx.conn
      |> api(ctx.token)
      |> post(
        "/api/v1/webhook-endpoints",
        Map.merge(%{url: @url, event_types: ["example:*"]}, attrs)
      )
      |> json_response(201)

    body["data"]
  end

  test "every operation answers in its schema", ctx do
    created = create(ctx, %{description: "Orders"})
    assert_schema(%{"data" => created}, "WebhookEndpointCreatedResponse")
    assert "whsec_" <> _ = created["secret"]
    id = created["id"]
    conn = api(ctx.conn, ctx.token)

    body = conn |> get("/api/v1/webhook-event-types") |> json_response(200)
    assert_schema(body, "WebhookEventTypeListResponse")
    assert Enum.any?(body["data"], &match?(%{"key" => "example", "types" => [_, _]}, &1))

    body = conn |> get("/api/v1/webhook-endpoints") |> json_response(200)
    assert_schema(body, "WebhookEndpointListResponse")

    body = conn |> get("/api/v1/webhook-endpoints/#{id}") |> json_response(200)
    assert_schema(body, "WebhookEndpointResponse")
    refute Jason.encode!(body) =~ created["secret"]

    body =
      conn
      |> patch("/api/v1/webhook-endpoints/#{id}", %{description: "New", enabled: false})
      |> json_response(200)

    assert_schema(body, "WebhookEndpointResponse")

    assert %{"description" => "New", "enabled" => false, "disabled_reason" => "manual"} =
             body["data"]

    body =
      conn |> patch("/api/v1/webhook-endpoints/#{id}", %{enabled: true}) |> json_response(200)

    assert body["data"]["enabled"]

    body = conn |> get("/api/v1/webhook-endpoints/#{id}/secret") |> json_response(200)
    assert_schema(body, "WebhookSecretResponse")
    assert body["data"]["secret"] == created["secret"]

    body = conn |> post("/api/v1/webhook-endpoints/#{id}/secret/rotate") |> json_response(200)
    assert_schema(body, "WebhookSecretResponse")
    assert body["data"]["previous_secret"] == created["secret"]

    body =
      conn
      |> post("/api/v1/webhook-endpoints/#{id}/test", %{type: "example:ping"})
      |> json_response(202)

    assert_schema(body, "WebhookDelivery")
    assert %{"test" => true, "event_type" => "example:ping", "status" => "pending"} = body
    delivery_id = body["id"]

    body = conn |> get("/api/v1/webhook-deliveries") |> json_response(200)
    assert_schema(body, "WebhookDeliveryListResponse")

    body = conn |> get("/api/v1/webhook-deliveries/#{delivery_id}") |> json_response(200)
    assert_schema(body, "WebhookDeliveryResponse")
    assert body["data"]["event"]["body"] =~ "Hello from the webhooks example"

    body =
      conn |> post("/api/v1/webhook-deliveries/#{delivery_id}/redeliver") |> json_response(202)

    assert_schema(body, "WebhookDelivery")

    assert conn |> delete("/api/v1/webhook-endpoints/#{id}") |> response(204)
    refute Repo.get(Endpoint, id)
  end

  test "an auth header value is accepted and never returned", ctx do
    created =
      create(ctx, %{auth_header: "Authorization", auth_value: "Bearer tok-123"})

    assert_schema(%{"data" => created}, "WebhookEndpointCreatedResponse")
    assert %{"auth_header" => "Authorization", "auth_value_set" => true} = created
    refute Map.has_key?(created, "auth_value")
    id = created["id"]

    for body <- [
          ctx.conn
          |> api(ctx.token)
          |> get("/api/v1/webhook-endpoints/#{id}")
          |> json_response(200),
          ctx.conn |> api(ctx.token) |> get("/api/v1/webhook-endpoints") |> json_response(200),
          ctx.conn
          |> api(ctx.token)
          |> patch("/api/v1/webhook-endpoints/#{id}", %{description: "Grok"})
          |> json_response(200)
        ] do
      refute Jason.encode!(body) =~ "tok-123"
    end

    assert Repo.get!(Endpoint, id).auth_value == "Bearer tok-123"

    cleared =
      ctx.conn
      |> api(ctx.token)
      |> patch("/api/v1/webhook-endpoints/#{id}", %{auth_header: ""})
      |> json_response(200)

    assert %{"auth_header" => nil, "auth_value_set" => false} = cleared["data"]
    assert Repo.get!(Endpoint, id).auth_value == nil
  end

  test "a read-only credential cannot reveal a secret", ctx do
    id = create(ctx)["id"]
    read_only = member_token(ctx.account, @manage, ["api:read"])

    assert ctx.conn
           |> api(read_only)
           |> get("/api/v1/webhook-endpoints/#{id}/secret")
           |> json_response(403) == @forbidden

    assert ctx.conn
           |> api(read_only)
           |> get("/api/v1/webhook-endpoints/#{id}")
           |> json_response(200)
  end

  test "a member with only webhooks:view is refused every write", ctx do
    id = create(ctx)["id"]
    viewer = ctx.conn |> api(member_token(ctx.account, ["webhooks:view"], @rw))

    assert viewer |> get("/api/v1/webhook-endpoints") |> json_response(200)

    for {method, path, body} <- [
          {:post, "/api/v1/webhook-endpoints", %{url: @url, event_types: ["example:*"]}},
          {:patch, "/api/v1/webhook-endpoints/#{id}", %{description: "x"}},
          {:delete, "/api/v1/webhook-endpoints/#{id}", %{}},
          {:get, "/api/v1/webhook-endpoints/#{id}/secret", %{}},
          {:post, "/api/v1/webhook-endpoints/#{id}/secret/rotate", %{}},
          {:post, "/api/v1/webhook-endpoints/#{id}/test", %{type: "example:ping"}}
        ] do
      assert viewer |> dispatch(@endpoint, method, path, body) |> json_response(403) == @forbidden,
             "#{method} #{path}"
    end

    assert Repo.get!(Endpoint, id).description == nil
  end

  describe "a service account key" do
    setup do
      config = Application.get_env(:goodbase, ServiceAccounts, [])

      TestEnv.put_env_on_exit(
        :goodbase,
        ServiceAccounts,
        Keyword.put(config, :external_permissions, @manage)
      )
    end

    test "manages the endpoints of its own account", ctx do
      token = service_account_api_key_fixture(ctx.account, permissions: @manage)
      ctx = %{ctx | token: token}
      id = create(ctx)["id"]
      assert Repo.get!(Endpoint, id).account_id == ctx.account.id
      theirs = endpoint_fixture(account_fixture())
      conn = api(ctx.conn, token)

      assert [%{"id" => ^id}] =
               (conn |> get("/api/v1/webhook-endpoints") |> json_response(200))["data"]

      assert conn |> get("/api/v1/webhook-event-types") |> json_response(200)

      assert %{"id" => delivery} =
               conn
               |> post("/api/v1/webhook-endpoints/#{id}/test", %{type: "example:ping"})
               |> json_response(202)

      assert conn |> get("/api/v1/webhook-deliveries/#{delivery}") |> json_response(200)

      assert conn
             |> post("/api/v1/webhook-deliveries/#{delivery}/redeliver")
             |> json_response(202)

      assert conn
             |> patch("/api/v1/webhook-endpoints/#{id}", %{description: "x"})
             |> json_response(200)

      assert conn |> post("/api/v1/webhook-endpoints/#{id}/secret/rotate") |> json_response(200)
      assert conn |> get("/api/v1/webhook-endpoints/#{theirs.id}") |> json_response(404)
      assert conn |> delete("/api/v1/webhook-endpoints/#{theirs.id}") |> json_response(404)
      assert conn |> delete("/api/v1/webhook-endpoints/#{id}") |> response(204)
    end

    test "queues test sends and redeliveries with webhooks:manage alone", ctx do
      id = create(ctx)["id"]
      token = service_account_api_key_fixture(ctx.account, permissions: ["webhooks:manage"])
      conn = api(ctx.conn, token)

      sent =
        conn
        |> post("/api/v1/webhook-endpoints/#{id}/test", %{type: "example:ping"})
        |> json_response(202)

      assert_schema(sent, "WebhookDelivery")
      assert %{"event_type" => "example:ping", "test" => true, "status" => "pending"} = sent

      again =
        conn
        |> post("/api/v1/webhook-deliveries/#{sent["id"]}/redeliver")
        |> json_response(202)

      assert_schema(again, "WebhookDelivery")
      assert %{"id" => same, "event_type" => "example:ping"} = again
      assert same == sent["id"]
      assert Repo.aggregate(Delivery, :count) == 1

      assert conn |> get("/api/v1/webhook-deliveries/#{same}") |> json_response(403) ==
               @forbidden
    end

    test "is refused without the permission or the scope", ctx do
      id = create(ctx)["id"]
      path = "/api/v1/webhook-endpoints/#{id}"
      viewer = service_account_api_key_fixture(ctx.account, permissions: ["webhooks:view"])
      none = service_account_api_key_fixture(ctx.account)

      reader =
        service_account_api_key_fixture(ctx.account, permissions: @manage, scopes: ["api:read"])

      assert ctx.conn |> api(viewer) |> get(path) |> json_response(200)
      assert ctx.conn |> api(none) |> get(path) |> json_response(403) == @forbidden

      for token <- [viewer, reader] do
        assert ctx.conn |> api(token) |> delete(path) |> json_response(403) == @forbidden

        assert ctx.conn |> api(token) |> get(path <> "/secret") |> json_response(403) ==
                 @forbidden
      end

      assert Repo.get(Endpoint, id)
    end
  end

  test "another account's ids are not found", ctx do
    other = account_fixture()
    endpoint = endpoint_fixture(other)
    {:ok, event} = Webhooks.emit(other.id, "example:ping", %{})
    delivery = Repo.get_by!(Delivery, event_id: event.id)
    conn = api(ctx.conn, ctx.token)

    for {method, path} <- [
          {:get, "/api/v1/webhook-endpoints/#{endpoint.id}"},
          {:patch, "/api/v1/webhook-endpoints/#{endpoint.id}"},
          {:delete, "/api/v1/webhook-endpoints/#{endpoint.id}"},
          {:get, "/api/v1/webhook-endpoints/#{endpoint.id}/secret"},
          {:post, "/api/v1/webhook-endpoints/#{endpoint.id}/secret/rotate"},
          {:post, "/api/v1/webhook-endpoints/#{endpoint.id}/test"},
          {:get, "/api/v1/webhook-deliveries/#{delivery.id}"},
          {:post, "/api/v1/webhook-deliveries/#{delivery.id}/redeliver"}
        ] do
      body = %{type: "example:ping", description: "x"}

      assert conn |> dispatch(@endpoint, method, path, body) |> json_response(404),
             "#{method} #{path}"
    end

    assert %{"data" => []} = conn |> get("/api/v1/webhook-deliveries") |> json_response(200)
  end

  test "validation errors", ctx do
    conn = api(ctx.conn, ctx.token)

    body =
      conn
      |> post("/api/v1/webhook-endpoints", %{
        url: "https://169.254.169.254/",
        event_types: ["example:*"]
      })
      |> json_response(422)

    assert_schema(body, "ValidationErrorResponse")
    assert %{"url" => [_]} = body["errors"]

    id = create(ctx)["id"]

    assert %{"errors" => %{"type" => _}} =
             conn
             |> post("/api/v1/webhook-endpoints/#{id}/test", %{type: "nope:x"})
             |> json_response(422)

    assert conn
           |> patch("/api/v1/webhook-endpoints/#{id}", %{enabled: "yes"})
           |> json_response(422)

    assert conn |> get("/api/v1/webhook-deliveries?limit=0") |> json_response(422)
    assert conn |> get("/api/v1/webhook-deliveries?status=lost") |> json_response(422)
    assert conn |> get("/api/v1/webhook-deliveries?since=yesterday") |> json_response(422)
  end

  test "test sends and redelivery to an endpoint that is off are a conflict", ctx do
    id = create(ctx)["id"]
    {:ok, event} = Webhooks.emit(ctx.account.id, "example:ping", %{})
    delivery = Repo.get_by!(Delivery, event_id: event.id)
    conn = api(ctx.conn, ctx.token)
    conn |> patch("/api/v1/webhook-endpoints/#{id}", %{enabled: false}) |> json_response(200)

    assert conn
           |> post("/api/v1/webhook-endpoints/#{id}/test", %{type: "example:ping"})
           |> json_response(409)

    assert conn
           |> post("/api/v1/webhook-deliveries/#{delivery.id}/redeliver")
           |> json_response(409)
  end

  test "pages deliveries with next_after", ctx do
    id = create(ctx)["id"]
    for _ <- 1..3, do: {:ok, _} = Webhooks.emit(ctx.account.id, "example:ping", %{})
    conn = api(ctx.conn, ctx.token)

    page1 =
      conn |> get("/api/v1/webhook-deliveries?limit=2&endpoint_id=#{id}") |> json_response(200)

    assert length(page1["data"]) == 2
    assert page1["next_after"]

    page2 =
      conn
      |> get("/api/v1/webhook-deliveries?limit=2&endpoint_id=#{id}&after=#{page1["next_after"]}")
      |> json_response(200)

    assert length(page2["data"]) == 1
    assert page2["next_after"] == nil
  end

  test "the spec lists the twelve operations with their access rules" do
    paths = ApiSpec.spec().paths

    operations =
      for {path, item} <- paths,
          String.starts_with?(path, "/api/v1/webhook-"),
          method <- [:get, :post, :patch, :delete],
          operation = Map.get(item, method),
          operation != nil,
          do: {method, path, operation}

    assert length(operations) == 12
    assert Enum.all?(operations, fn {_, _, op} -> op.tags == ["Webhooks"] end)
    assert Enum.all?(operations, fn {_, _, op} -> op.extensions["x-access"]["cross_account"] end)

    assert Enum.all?(operations, fn {_, _, op} ->
             Enum.any?(op.parameters || [], fn param ->
               param.in == :header and to_string(param.name) == "X-Goodbase-Account"
             end)
           end)

    {_, _, secret} =
      Enum.find(operations, &match?({:get, "/api/v1/webhook-endpoints/{id}/secret", _}, &1))

    assert secret.extensions["x-access"]["scope"] == "api:write"
  end

  test "the mounted routes pass ApiAccess's start-up check" do
    routes =
      WebhooksTestWeb.ApiRouter.__routes__()
      |> Enum.filter(&String.starts_with?(&1.path, "/api/v1/webhook"))

    assert length(routes) == 12
    assert GoodBaseWeb.ApiAccess.validate_routes(routes) == :ok
  end

  test "cross-account admin API keys manage outbound webhooks for the selected account only", %{
    conn: conn
  } do
    operator = superadmin_fixture()
    alpha = account_fixture(%{name: "Webhook Alpha"})
    beta = account_fixture(%{name: "Webhook Beta"})

    {_key, install_token} = admin_api_key_fixture(operator, scopes: @rw)

    {_key, read_token} =
      admin_api_key_fixture(operator, scopes: ["api:read"], cross_account: true)

    {_key, rw_token} = admin_api_key_fixture(operator, scopes: @rw, cross_account: true)

    # Installation-only admin key is refused even with header.
    assert conn
           |> api(install_token)
           |> put_req_header("x-goodbase-account", alpha.slug)
           |> get("/api/v1/webhook-endpoints")
           |> json_response(403) == @forbidden

    # Cross-account key requires X-Goodbase-Account header.
    assert conn
           |> api(read_token)
           |> get("/api/v1/webhook-endpoints")
           |> json_response(400)

    # Create endpoint in Alpha, inspect, reveal/rotate secret, send test, redeliver.
    alpha_conn = fn c ->
      c |> api(rw_token) |> put_req_header("x-goodbase-account", alpha.slug)
    end

    beta_conn = fn c -> c |> api(rw_token) |> put_req_header("x-goodbase-account", beta.slug) end

    assert %{"data" => [_ | _]} =
             conn
             |> api(read_token)
             |> put_req_header("x-goodbase-account", alpha.slug)
             |> get("/api/v1/webhook-event-types")
             |> json_response(200)

    created =
      conn
      |> alpha_conn.()
      |> post("/api/v1/webhook-endpoints", %{url: @url, event_types: ["example:*"]})
      |> json_response(201)

    endpoint_id = created["data"]["id"]
    assert "whsec_" <> _ = created["data"]["secret"]

    # Read-only cross-account key reads endpoints but cannot reveal secret or mutate.
    assert %{"data" => [%{"id" => ^endpoint_id}]} =
             conn
             |> api(read_token)
             |> put_req_header("x-goodbase-account", alpha.slug)
             |> get("/api/v1/webhook-endpoints")
             |> json_response(200)

    secret_denied =
      conn
      |> api(read_token)
      |> put_req_header("x-goodbase-account", alpha.slug)
      |> get("/api/v1/webhook-endpoints/#{endpoint_id}/secret")

    assert json_response(secret_denied, 403) == @forbidden

    assert get_resp_header(secret_denied, "www-authenticate") ==
             [~s|Bearer error="insufficient_scope", scope="api:write"|]

    # Secret reveal, rotate, update, test send, delivery read, redeliver all work in Alpha.
    assert %{"data" => %{"secret" => original_secret}} =
             conn
             |> alpha_conn.()
             |> get("/api/v1/webhook-endpoints/#{endpoint_id}/secret")
             |> json_response(200)

    assert %{"data" => %{"secret" => rotated_secret, "previous_secret" => ^original_secret}} =
             conn
             |> alpha_conn.()
             |> post("/api/v1/webhook-endpoints/#{endpoint_id}/secret/rotate")
             |> json_response(200)

    assert rotated_secret != original_secret

    assert %{"data" => %{"description" => "Updated"}} =
             conn
             |> alpha_conn.()
             |> patch("/api/v1/webhook-endpoints/#{endpoint_id}", %{description: "Updated"})
             |> json_response(200)

    delivery =
      conn
      |> alpha_conn.()
      |> post("/api/v1/webhook-endpoints/#{endpoint_id}/test", %{type: "example:ping"})
      |> json_response(202)

    delivery_id = delivery["id"]

    assert %{"data" => [%{"id" => ^delivery_id}]} =
             conn
             |> alpha_conn.()
             |> get("/api/v1/webhook-deliveries")
             |> json_response(200)

    assert %{"data" => %{"id" => ^delivery_id}} =
             conn
             |> alpha_conn.()
             |> get("/api/v1/webhook-deliveries/#{delivery_id}")
             |> json_response(200)

    assert %{"id" => ^delivery_id} =
             conn
             |> alpha_conn.()
             |> post("/api/v1/webhook-deliveries/#{delivery_id}/redeliver")
             |> json_response(202)

    # Tenant isolation: Beta sees neither Alpha's endpoint nor its delivery.
    assert %{"data" => []} =
             conn |> beta_conn.() |> get("/api/v1/webhook-endpoints") |> json_response(200)

    assert %{"data" => []} =
             conn |> beta_conn.() |> get("/api/v1/webhook-deliveries") |> json_response(200)

    assert conn
           |> beta_conn.()
           |> get("/api/v1/webhook-endpoints/#{endpoint_id}")
           |> json_response(404)

    assert conn
           |> beta_conn.()
           |> get("/api/v1/webhook-endpoints/#{endpoint_id}/secret")
           |> json_response(404)

    assert conn
           |> beta_conn.()
           |> get("/api/v1/webhook-deliveries/#{delivery_id}")
           |> json_response(404)

    assert conn
           |> beta_conn.()
           |> delete("/api/v1/webhook-endpoints/#{endpoint_id}")
           |> json_response(404)

    # Delete succeeds in Alpha.
    assert conn
           |> alpha_conn.()
           |> delete("/api/v1/webhook-endpoints/#{endpoint_id}")
           |> response(204)
  end
end
