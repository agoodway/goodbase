defmodule GoodBaseWeb.Webhooks.ApiTest do
  use GoodBase.WebhooksWebCase

  import GoodBase.WebhooksWebCase, only: [api_token: 3]

  alias GoodBase.Repo
  alias GoodBase.Webhooks
  alias GoodBase.Webhooks.{Delivery, Endpoint}
  alias GoodBaseWeb.ApiSpec

  @manage ["webhooks:view", "webhooks:manage"]
  @rw ["api:read", "api:write"]
  @url "https://93.184.215.14/hook"
  @forbidden %{"errors" => %{"detail" => "Forbidden - insufficient permissions"}}

  setup %{conn: conn} do
    account = account_fixture()
    %{conn: conn, account: account, token: api_token(account, @manage, @rw)}
  end

  defp api(conn, token) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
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

  test "a read-only key cannot reveal a secret", ctx do
    id = create(ctx)["id"]
    read_only = api_token(ctx.account, @manage, ["api:read"])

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
    viewer = ctx.conn |> api(api_token(ctx.account, ["webhooks:view"], @rw))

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
end
