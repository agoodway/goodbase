defmodule GoodBase.Webhooks.Inbound.AccountExecutionTest do
  use GoodBase.DataCase, async: false

  import Ecto.Query
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBase.InboundWebhooksFixtures

  alias GoodBase.Accounts.ServiceAccount
  alias GoodBase.{Authorization, Repo, ServiceAccounts}
  alias GoodBase.Webhooks.Inbound

  alias GoodBase.Webhooks.Inbound.{
    ActionAuthority,
    Catalog,
    Endpoint,
    Event,
    ExecutionResolver,
    ProcessJob
  }

  # Runs inline (timeout: 0), so it reports to the test process via self().
  defmodule SyncContact do
    use Jido.Action,
      name: "sync_contact",
      description: "Sync a contact",
      schema: [email: [type: :string, required: true]]

    use GoodBase.Webhooks.Inbound.Action,
      key: "sync_contact",
      scope: :both,
      verifier: :bearer,
      permissions: ["fixture:view"]

    @impl Jido.Action
    def run(params, %{scope: scope} = context) do
      authorized =
        scope && match?({:ok, _}, Authorization.authorize(scope, "fixture:view"))

      send(self(), {:ran, params, scope, authorized, context.webhook.event_type})

      case context.webhook.event_type do
        "fail" -> {:error, "downstream unavailable"}
        _ -> {:ok, %{}}
      end
    end
  end

  setup do
    prev_inbound = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
    prev_services = Application.get_env(:goodbase, ServiceAccounts)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: [SyncContact])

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
    user = user_fixture()
    account_user_fixture(user, account, :owner)
    owner = account_scope_fixture(user, account)
    a = inbound_service_account_fixture(account.id, permissions: ["fixture:view"])
    b = inbound_service_account_fixture(account.id, permissions: ["fixture:view"])

    {:ok, ep} =
      Inbound.create_account_endpoint(owner, %{
        "name" => "CRM",
        "handler" => "sync_contact",
        "service_account_id" => a.id
      })

    %{account: account, owner: owner, a: a, b: b, endpoint: Repo.get!(Endpoint, ep.id)}
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)

  defp receive_event(endpoint, type, external_id \\ nil) do
    Inbound.record_event(endpoint, %{
      external_id: external_id,
      event_type: type,
      raw_body: ~s|{"email":"ada@example.org","account_id":"forged"}|
    })
  end

  defp process(ids, manual \\ false),
    do: ProcessJob.run(%{"ids" => List.wrap(ids), "manual" => manual})

  defp reload(%Endpoint{id: id}), do: Repo.get!(Endpoint, id)

  defp force_due(event_id) do
    Repo.update_all(from(e in Event, where: e.id == ^event_id),
      set: [next_attempt_at: DateTime.utc_now(), status: :pending]
    )
  end

  test "account actions pass catalog validation once the resolver is registered" do
    assert Catalog.validate!() == :ok
  end

  test "accepted events capture the current grant and run as its service account", ctx do
    {:ok, event} = receive_event(ctx.endpoint, "contact.created")
    assert event.grant_id == ctx.endpoint.current_grant_id

    assert process(event.id) == %{"processed" => 1}
    assert_received {:ran, %{email: "ada@example.org"}, scope, true, "contact.created"}
    assert %ServiceAccount{id: id} = scope.service_account
    assert id == ctx.a.id
    assert scope.account.id == ctx.account.id
    assert MapSet.equal?(scope.permissions, MapSet.new(["fixture:view"]))
  end

  test "retries and replays keep the original grant after a rebind, until it is revoked",
       ctx do
    {:ok, old} = receive_event(ctx.endpoint, "fail")
    assert process(old.id) == %{"retrying" => 1}
    assert_received {:ran, _, %{service_account: %{id: a_id}}, true, "fail"}
    assert a_id == ctx.a.id

    {:ok, grant_b} = Inbound.bind_account_endpoint(ctx.owner, ctx.endpoint.id, ctx.b.id)

    force_due(old.id)
    assert process(old.id) == %{"retrying" => 1}
    assert_received {:ran, _, %{service_account: %{id: ^a_id}}, true, "fail"}

    assert process(old.id, true) == %{"failed" => 1}
    assert_received {:ran, _, %{service_account: %{id: ^a_id}}, true, "fail"}

    {:ok, new} = receive_event(reload(ctx.endpoint), "contact.created")
    assert new.grant_id == grant_b.id
    assert process(new.id) == %{"processed" => 1}
    assert_received {:ran, _, %{service_account: %{id: b_id}}, true, _}
    assert b_id == ctx.b.id

    {:ok, _} =
      Inbound.revoke_account_grant(ctx.owner, ctx.endpoint.id, old.grant_id, "rotated")

    force_due(old.id)
    assert process(old.id) == %{"failed" => 1}
    assert process(old.id, true) == %{"failed" => 1}
    refute_received {:ran, _, _, _, _}
    assert Repo.get!(Event, old.id).last_error =~ "no longer authorizes"

    # B's grant and the endpoint are unaffected.
    assert reload(ctx.endpoint).enabled
    {:ok, after_revoke} = receive_event(reload(ctx.endpoint), "contact.created")
    assert process(after_revoke.id) == %{"processed" => 1}
  end

  test "a generation change, suspension or lost permission denies execution", ctx do
    {:ok, ev1} = receive_event(ctx.endpoint, "contact.created")

    Repo.update_all(from(s in ServiceAccount, where: s.id == ^ctx.a.id),
      inc: [generation: 1]
    )

    assert process(ev1.id) == %{"failed" => 1}

    a2 = inbound_service_account_fixture(ctx.account.id, permissions: ["fixture:view"])
    {:ok, _} = Inbound.bind_account_endpoint(ctx.owner, ctx.endpoint.id, a2.id)
    {:ok, ev2} = receive_event(reload(ctx.endpoint), "contact.created")

    Repo.delete_all(from p in ServiceAccount.Permission, where: p.service_account_id == ^a2.id)

    assert process(ev2.id) == %{"failed" => 1}
    refute_received {:ran, _, _, _, _}
  end

  test "an event without a grant never runs and never borrows the current one", ctx do
    legacy = inbound_event_fixture(ctx.endpoint, grant_id: nil, raw_body: ~s|{"email":"a@b.c"}|)
    assert process(legacy.id) == %{"failed" => 1}
    refute_received {:ran, _, _, _, _}
  end

  test "a temporary resolver outage is retried instead of failing permanently", ctx do
    {:ok, event} = receive_event(ctx.endpoint, "contact.created")
    services = Application.get_env(:goodbase, ServiceAccounts)

    Application.put_env(
      :goodbase,
      ServiceAccounts,
      Keyword.put(services, :loaders, [__MODULE__.Down])
    )

    assert process(event.id) == %{"retrying" => 1}
    refute_received {:ran, _, _, _, _}
  end

  defmodule Down do
    @moduledoc false
    def load_scope(_scope, _principal), do: raise("database unavailable")
  end

  test "a request verified before a rebind or revocation is not stored", ctx do
    verified = ctx.endpoint
    {:ok, _} = Inbound.bind_account_endpoint(ctx.owner, ctx.endpoint.id, ctx.b.id)

    assert {:error, :endpoint_changed} = receive_event(verified, "contact.created")

    {:ok, _} =
      Inbound.revoke_account_grant(
        ctx.owner,
        ctx.endpoint.id,
        reload(ctx.endpoint).current_grant_id,
        "leaked"
      )

    assert {:error, :endpoint_changed} = receive_event(reload(ctx.endpoint), "contact.created")
    assert Repo.aggregate(Event, :count) == 0
  end

  test "a duplicate after a rebind keeps the original grant and enqueues nothing", ctx do
    {:ok, first} = receive_event(ctx.endpoint, "contact.created", "evt_1")
    {:ok, _} = Inbound.bind_account_endpoint(ctx.owner, ctx.endpoint.id, ctx.b.id)

    assert {:ok, :duplicate} = receive_event(reload(ctx.endpoint), "contact.created", "evt_1")
    assert Repo.get!(Event, first.id).grant_id == first.grant_id
    assert Repo.aggregate(Event, :count) == 1
  end

  test "a guarded write fails once the grant is revoked, even with a scope loaded earlier",
       ctx do
    {:ok, event} = receive_event(ctx.endpoint, "contact.created")
    {:ok, scope} = ActionAuthority.scope_for(SyncContact, event)

    assert {:ok, :wrote} =
             Authorization.permission_transaction(scope, "fixture:view", fn _ -> {:ok, :wrote} end)

    {:ok, _} = Inbound.revoke_account_grant(ctx.owner, ctx.endpoint.id, event.grant_id, "x")

    assert {:error, :unauthorized} =
             Authorization.permission_transaction(scope, "fixture:view", fn _ ->
               flunk("wrote under a revoked grant")
             end)
  end

  test "a stale or suspended service account stops intake, enable and replay", ctx do
    {:ok, ev} = receive_event(ctx.endpoint, "contact.created")

    Repo.update_all(from(s in ServiceAccount, where: s.id == ^ctx.a.id),
      inc: [generation: 1]
    )

    assert {:error, :endpoint_changed} = receive_event(ctx.endpoint, "contact.created")
    assert {:error, :grant_revoked} = Inbound.replay_account_event(ctx.owner, ev.id)
    assert {:ok, _} = Inbound.disable_account_endpoint(ctx.owner, ctx.endpoint.id)
    assert {:error, :grant_required} = Inbound.enable_account_endpoint(ctx.owner, ctx.endpoint.id)
  end

  test "narrowing an action's permissions drops removed permissions from existing grants", ctx do
    prev_services = Application.get_env(:goodbase, ServiceAccounts)

    Application.put_env(
      :goodbase,
      ServiceAccounts,
      Keyword.put(prev_services, :safe_permissions, ["fixture:view", "fixture:manage"])
    )

    sa =
      inbound_service_account_fixture(ctx.account.id,
        permissions: ["fixture:view", "fixture:manage"]
      )

    grant =
      inbound_grant_fixture(ctx.endpoint, sa, permissions: ["fixture:view", "fixture:manage"])

    event =
      inbound_event_fixture(ctx.endpoint, grant_id: grant.id, raw_body: ~s|{"email":"a@b.c"}|)

    assert {:ok, scope} = ActionAuthority.scope_for(SyncContact, event)
    assert MapSet.equal?(scope.permissions, MapSet.new(["fixture:view"]))
    refute MapSet.member?(scope.permissions, "fixture:manage")
  end

  test "the same :both action gets no scope for installation events" do
    installation = inbound_endpoint_fixture(handler: "sync_contact", auth_type: :bearer)
    event = inbound_event_fixture(installation, raw_body: ~s|{"email":"a@b.c"}|)

    assert process(event.id) == %{"processed" => 1}
    assert_received {:ran, _, nil, nil, _}
  end
end
