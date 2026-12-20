defmodule GoodBaseWeb.Webhooks.Inbound.AccountGrantsApiTest do
  use GoodBase.WebhooksWebCase

  import GoodBase.InboundWebhooksFixtures
  import GoodBase.WebhooksWebCase, only: [api: 2, member_token: 3]
  import OpenApiSpex.TestAssertions

  alias GoodBase.{Repo, ServiceAccounts}
  alias GoodBase.Webhooks.Inbound.{Endpoint, ExecutionResolver}
  alias GoodBaseWeb.{ApiAccess, ApiSpec}

  defmodule ApiContact do
    use Jido.Action, name: "api_contact", description: "Create a contact", schema: []

    use GoodBase.Webhooks.Inbound.Action,
      key: "api_contact",
      scope: :account,
      verifier: :bearer,
      permissions: ["fixture:view"]

    @impl Jido.Action
    def run(_params, _context), do: {:ok, %{}}
  end

  @delegator [
    "inbound_webhooks:view",
    "inbound_webhooks:manage",
    "service_accounts:view",
    "service_accounts:delegate",
    "fixture:view"
  ]
  @rw ["api:read", "api:write"]

  setup do
    prev_inbound = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
    prev_services = Application.get_env(:goodbase, ServiceAccounts)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [GoodBase.Webhooks.Inbound.Example, ApiContact]
    )

    Application.put_env(
      :goodbase,
      ServiceAccounts,
      (prev_services || [])
      |> Keyword.put(:safe_permissions, ["fixture:view"])
      |> Keyword.update(:resolvers, [inbound_webhooks: ExecutionResolver], fn resolvers ->
        Keyword.put(resolvers, :inbound_webhooks, ExecutionResolver)
      end)
    )

    on_exit(fn ->
      restore(:goodbase_webhooks, GoodBase.Webhooks.Inbound, prev_inbound)
      restore(:goodbase, ServiceAccounts, prev_services)
    end)

    account = account_fixture()

    %{
      account: account,
      token: member_token(account, @delegator, @rw),
      manager_token:
        member_token(account, ["inbound_webhooks:view", "inbound_webhooks:manage"], @rw),
      other_token: member_token(account_fixture(), @delegator, @rw),
      a: inbound_service_account_fixture(account.id, permissions: ["fixture:view"]),
      b: inbound_service_account_fixture(account.id, permissions: ["fixture:view"]),
      spec: ApiSpec.spec()
    }
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)

  defp api(token) do
    build_conn()
    |> api(token)
    |> put_req_header("content-type", "application/json")
  end

  defp create(token, body), do: api(token) |> post("/api/v1/inbound-webhooks/endpoints", body)

  defp grants(token, ep_id),
    do: api(token) |> get("/api/v1/inbound-webhooks/endpoints/#{ep_id}/grants")

  test "the grant operations carry access rules and validate", %{spec: spec} do
    assert ApiAccess.validate_routes() == :ok

    revoke =
      spec.paths["/api/v1/inbound-webhooks/endpoints/{endpoint_id}/grants/{grant_id}/revoke"]

    assert revoke.post.extensions["x-access"] == %{
             "scope" => "api:write",
             "permission" => "inbound_webhooks:manage"
           }

    list = spec.paths["/api/v1/inbound-webhooks/endpoints/{endpoint_id}/grants"]

    assert list.get.extensions["x-access"] == %{
             "scope" => "api:read",
             "permission" => "inbound_webhooks:view"
           }
  end

  test "create, rebind, list and revoke through the API", ctx do
    handlers = api(ctx.token) |> get("/api/v1/inbound-webhooks/handlers") |> json_response(200)
    assert_schema(handlers, "InboundWebhookHandlerListResponse", ctx.spec)
    action = Enum.find(handlers["data"], &(&1["key"] == "api_contact"))
    assert action["action"] == true
    assert action["permissions"] == ["fixture:view"]

    created =
      ctx.token
      |> create(%{name: "CRM", handler: "api_contact", service_account_id: ctx.a.id})
      |> json_response(201)

    assert_schema(created, "InboundWebhookEndpointCreatedResponse", ctx.spec)
    ep_id = created["data"]["id"]
    first = created["data"]["current_grant_id"]
    assert is_binary(first)

    # Caller-supplied authority is ignored; the account and grant come from the server.
    event = inbound_event_fixture(Repo.get!(Endpoint, ep_id), grant_id: first)

    rebound =
      api(ctx.token)
      |> post("/api/v1/inbound-webhooks/endpoints/#{ep_id}/grants", %{
        service_account_id: ctx.b.id
      })
      |> json_response(201)

    assert_schema(rebound, "InboundWebhookGrantResponse", ctx.spec)
    assert rebound["data"]["service_account_id"] == ctx.b.id

    shown =
      api(ctx.token) |> get("/api/v1/inbound-webhooks/endpoints/#{ep_id}") |> json_response(200)

    assert shown["data"]["current_grant_id"] == rebound["data"]["id"]

    ev =
      api(ctx.token) |> get("/api/v1/inbound-webhooks/events/#{event.id}") |> json_response(200)

    assert_schema(ev, "InboundWebhookEventResponse", ctx.spec)
    assert ev["data"]["grant_id"] == first

    listed = grants(ctx.token, ep_id) |> json_response(200)
    assert_schema(listed, "InboundWebhookGrantListResponse", ctx.spec)
    assert Enum.map(listed["data"], & &1["id"]) == [rebound["data"]["id"], first]

    revoke_path = "/api/v1/inbound-webhooks/endpoints/#{ep_id}/grants/#{first}/revoke"
    assert api(ctx.token) |> post(revoke_path, %{reason: " "}) |> json_response(422)

    revoked = api(ctx.token) |> post(revoke_path, %{reason: "rotated"}) |> json_response(200)
    assert_schema(revoked, "InboundWebhookGrantResponse", ctx.spec)
    assert revoked["data"]["revoke_reason"] == "rotated"

    again = api(ctx.token) |> post(revoke_path, %{reason: "again"}) |> json_response(200)
    assert again["data"]["revoke_reason"] == "rotated"

    assert api(ctx.token)
           |> post("/api/v1/inbound-webhooks/events/#{event.id}/replay")
           |> json_response(409)
  end

  test "denial, invalid input and cross-account isolation", ctx do
    assert ctx.manager_token
           |> create(%{name: "CRM", handler: "api_contact", service_account_id: ctx.a.id})
           |> json_response(403)

    assert ctx.token |> create(%{name: "CRM", handler: "api_contact"}) |> json_response(422)

    assert ctx.token
           |> create(%{name: "Ex", handler: "example", service_account_id: ctx.a.id})
           |> json_response(422)

    created =
      ctx.token
      |> create(%{name: "CRM", handler: "api_contact", service_account_id: ctx.a.id})
      |> json_response(201)

    ep_id = created["data"]["id"]
    grant_id = created["data"]["current_grant_id"]

    # Grant history names service accounts, so viewing it needs service_accounts:view.
    assert grants(ctx.manager_token, ep_id) |> json_response(403)

    assert api(ctx.token)
           |> post("/api/v1/inbound-webhooks/endpoints/#{ep_id}/grants", %{
             service_account_id: "nope"
           })
           |> json_response(422)

    # Credential controls need the grant's delegation rights.
    assert api(ctx.manager_token)
           |> get("/api/v1/inbound-webhooks/endpoints/#{ep_id}/secret")
           |> json_response(403)

    assert grants(ctx.other_token, ep_id) |> json_response(404)

    assert api(ctx.other_token)
           |> post("/api/v1/inbound-webhooks/endpoints/#{ep_id}/grants/#{grant_id}/revoke", %{
             reason: "x"
           })
           |> json_response(404)

    assert Repo.get!(Endpoint, ep_id).current_grant_id == grant_id
  end

  test "revoking the current grant turns intake off until rebind and explicit enable", ctx do
    created =
      ctx.token
      |> create(%{name: "CRM", handler: "api_contact", service_account_id: ctx.a.id})
      |> json_response(201)

    ep_id = created["data"]["id"]
    grant_id = created["data"]["current_grant_id"]

    api(ctx.token)
    |> post("/api/v1/inbound-webhooks/endpoints/#{ep_id}/grants/#{grant_id}/revoke", %{
      reason: "leak"
    })
    |> json_response(200)

    patch_path = "/api/v1/inbound-webhooks/endpoints/#{ep_id}"
    assert api(ctx.token) |> patch(patch_path, %{enabled: true}) |> json_response(409)

    api(ctx.token)
    |> post("/api/v1/inbound-webhooks/endpoints/#{ep_id}/grants", %{service_account_id: ctx.a.id})
    |> json_response(201)

    assert %{"data" => %{"enabled" => false}} =
             api(ctx.token) |> get(patch_path) |> json_response(200)

    assert %{"data" => %{"enabled" => true}} =
             api(ctx.token) |> patch(patch_path, %{enabled: true}) |> json_response(200)
  end

  test "installation endpoint API rejects service_account_id and OpenAPI covers new grant fields and conflicts",
       ctx do
    {_key, admin_token} = admin_api_key_fixture(scopes: ["api:write"])

    assert api(admin_token)
           |> post("/api/v1/admin/inbound-webhooks/endpoints", %{
             name: "Inst",
             handler: "api_contact",
             service_account_id: ctx.a.id
           })
           |> json_response(422)

    created_schema = ctx.spec.components.schemas["InboundWebhookEndpointCreatedResponse"]
    assert Map.has_key?(created_schema.properties.data.properties, :current_grant_id)

    event_schema = ctx.spec.components.schemas["InboundWebhookEventResponse"]
    assert Map.has_key?(event_schema.properties.data.properties, :grant_id)

    grants_path = ctx.spec.paths["/api/v1/inbound-webhooks/endpoints/{endpoint_id}/grants"]
    assert Map.has_key?(grants_path.post.responses, 409)

    endpoint_path = ctx.spec.paths["/api/v1/inbound-webhooks/endpoints/{id}"]
    assert Map.has_key?(endpoint_path.patch.responses, 409)
  end
end
