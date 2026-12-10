defmodule GoodBase.Webhooks.Inbound.ContextTest do
  use GoodBase.DataCase, async: false

  import Ecto.Query
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBase.InboundWebhooksFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBase.Repo
  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.Endpoint

  defmodule ConfigurableContextHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "configurable_ctx",
      name: "Configurable Context",
      verifier: :configurable

    @impl true
    def handle_event(_event), do: :ok
  end

  setup do
    prev = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [GoodBase.Webhooks.Inbound.Example, ConfigurableContextHandler]
    )

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
        val -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, val)
      end
    end)

    account = account_fixture()
    superadmin = superadmin_fixture()
    owner = user_fixture()
    account_user_fixture(owner, account, :owner)

    %{
      account: account,
      superadmin: superadmin,
      superadmin_scope: Scope.for_user(superadmin),
      owner_scope: account_scope_fixture(owner, account)
    }
  end

  test "refuses non-superadmin users (including account owners) on every read and write", %{
    owner_scope: owner_scope
  } do
    ep = inbound_endpoint_fixture()
    ev = inbound_event_fixture(ep)

    assert Inbound.list_handlers(owner_scope) == {:error, :unauthorized}
    assert Inbound.list_endpoints(owner_scope) == {:error, :unauthorized}
    assert Inbound.get_endpoint(owner_scope, ep.id) == {:error, :unauthorized}

    assert Inbound.create_endpoint(owner_scope, %{name: "X", handler: "example"}) ==
             {:error, :unauthorized}

    assert Inbound.update_endpoint(owner_scope, ep.id, %{name: "Y"}) == {:error, :unauthorized}
    assert Inbound.enable_endpoint(owner_scope, ep.id) == {:error, :unauthorized}
    assert Inbound.disable_endpoint(owner_scope, ep.id) == {:error, :unauthorized}
    assert Inbound.delete_endpoint(owner_scope, ep.id) == {:error, :unauthorized}
    assert Inbound.reveal_secret(owner_scope, ep.id) == {:error, :unauthorized}
    assert Inbound.rotate_secret(owner_scope, ep.id) == {:error, :unauthorized}
    assert Inbound.list_events(owner_scope) == {:error, :unauthorized}
    assert Inbound.get_event(owner_scope, ev.id) == {:error, :unauthorized}
    assert Inbound.replay_event(owner_scope, ev.id) == {:error, :unauthorized}
  end

  test "creates endpoints with generated or pasted secrets, updates, toggles, and deletes", %{
    superadmin_scope: scope
  } do
    assert {:ok, [%{key: "example", verifier_mode: :pinned, auth_type: :standard_webhooks} | _]} =
             Inbound.list_handlers(scope)

    {:ok, generated} =
      Inbound.create_endpoint(scope, %{
        "name" => "Generated",
        "handler" => "example",
        "token" => "whin_forged"
      })

    assert String.starts_with?(generated.token, "whin_")
    refute generated.token == "whin_forged"
    assert String.starts_with?(generated.secret, "whsec_")
    assert Inbound.endpoint_url(generated) =~ "/webhooks/in/#{generated.token}"

    pasted_secret = Endpoint.new_secret(:standard_webhooks)

    {:ok, pasted} =
      Inbound.create_endpoint(scope, %{
        name: "Pasted",
        handler: "example",
        secret: pasted_secret
      })

    assert pasted.secret == pasted_secret

    assert {:error, changeset} =
             Inbound.create_endpoint(scope, %{
               name: "Bad Secret",
               handler: "example",
               secret: "invalid"
             })

    assert errors_on(changeset)[:secret]

    {:ok, updated} =
      Inbound.update_endpoint(scope, generated.id, %{
        name: "Renamed",
        description: "Updated desc",
        enabled: false
      })

    assert updated.name == "Renamed"
    assert updated.description == "Updated desc"
    assert updated.enabled == false
    assert updated.token == generated.token

    {:ok, reenabled} = Inbound.enable_endpoint(scope, generated.id)
    assert reenabled.enabled == true

    {:ok, _} = Inbound.delete_endpoint(scope, pasted.id)
    assert Inbound.get_endpoint(scope, pasted.id) == {:error, :not_found}
  end

  test "rotates secrets with default 24h overlap, 0h immediate revoke, and pasted secrets", %{
    superadmin_scope: scope
  } do
    {:ok, ep} = Inbound.create_endpoint(scope, %{name: "Rot", handler: "example"})
    s1 = ep.secret

    {:ok, r1} = Inbound.rotate_secret(scope, ep.id)
    assert r1.secret != s1
    assert {:ok, revealed} = Inbound.reveal_secret(scope, ep.id)
    assert revealed.secret == r1.secret
    assert revealed.previous_secret == s1
    assert DateTime.diff(revealed.previous_secret_expires_at, DateTime.utc_now()) > 23 * 3600

    pasted_s3 = Endpoint.new_secret(:standard_webhooks)
    {:ok, r2} = Inbound.rotate_secret(scope, ep.id, %{secret: pasted_s3, overlap_hours: 0})
    assert r2.secret == pasted_s3
    assert {:ok, revealed2} = Inbound.reveal_secret(scope, ep.id)
    assert revealed2.previous_secret == nil
    assert revealed2.previous_secret_expires_at == nil
  end

  test "impersonating superadmin is refused create, reveal, rotate, and auth changes, but may disable",
       %{superadmin: superadmin} do
    {:ok, ep} =
      Inbound.create_endpoint(Scope.for_user(superadmin), %{
        name: "Imp",
        handler: "configurable_ctx",
        auth_type: :bearer
      })

    impersonating_scope = %{Scope.for_user(superadmin) | impersonator: user_fixture()}

    assert Inbound.create_endpoint(impersonating_scope, %{name: "No", handler: "example"}) ==
             {:error, :unauthorized}

    assert Inbound.reveal_secret(impersonating_scope, ep.id) == {:error, :unauthorized}
    assert Inbound.rotate_secret(impersonating_scope, ep.id) == {:error, :unauthorized}

    assert Inbound.update_endpoint(impersonating_scope, ep.id, %{
             auth_type: :header_secret,
             auth_config: %{"header" => "x-tok"}
           }) == {:error, :unauthorized}

    assert {:ok, disabled} = Inbound.disable_endpoint(impersonating_scope, ep.id)
    assert disabled.enabled == false
  end

  test "lists, filters, paginates, excludes account-scoped rows, and replays events", %{
    superadmin_scope: scope,
    account: account
  } do
    ep = inbound_endpoint_fixture()
    acct_ep = inbound_endpoint_fixture(account_id: account.id)
    acct_ev = inbound_event_fixture(acct_ep)

    assert Inbound.get_endpoint(scope, acct_ep.id) == {:error, :not_found}
    assert Inbound.get_event(scope, acct_ev.id) == {:error, :not_found}

    t1 = DateTime.add(DateTime.utc_now(), -30)
    t2 = DateTime.add(DateTime.utc_now(), -20)
    t3 = DateTime.add(DateTime.utc_now(), -10)

    e1 = inbound_event_fixture(ep, received_at: t1, status: :processed, event_type: "a:one")
    e2 = inbound_event_fixture(ep, received_at: t2, status: :failed, event_type: "a:two")
    e3 = inbound_event_fixture(ep, received_at: t3, status: :failed, event_type: "a:two")

    {:ok, page1} = Inbound.list_events(scope, limit: 2)
    assert Enum.map(page1.events, & &1.id) == [e3.id, e2.id]
    assert page1.next_after == e2.id

    {:ok, page2} = Inbound.list_events(scope, limit: 2, after: page1.next_after)
    assert Enum.map(page2.events, & &1.id) == [e1.id]
    assert page2.next_after == nil

    {:ok, filtered} = Inbound.list_events(scope, status: :failed, event_type: "a:two")
    assert Enum.map(filtered.events, & &1.id) == [e3.id, e2.id]

    before =
      Repo.aggregate(
        from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
        :count
      )

    assert {:ok, _} = Inbound.replay_event(scope, e2.id)

    assert Repo.aggregate(
             from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
             :count
           ) == before + 1
  end

  test "writes audit log entries without exposing secrets", %{superadmin_scope: scope} do
    prev_audit = Application.get_env(:goodbase, GoodBase.Audit)

    Application.put_env(:goodbase, GoodBase.Audit,
      api_key: "test_key",
      base_url: "https://goodaudit.test"
    )

    on_exit(fn ->
      case prev_audit do
        nil -> Application.delete_env(:goodbase, GoodBase.Audit)
        val -> Application.put_env(:goodbase, GoodBase.Audit, val)
      end
    end)

    {:ok, ep} = Inbound.create_endpoint(scope, %{name: "Audit", handler: "example"})
    {:ok, _} = Inbound.reveal_secret(scope, ep.id)
    {:ok, rotated} = Inbound.rotate_secret(scope, ep.id)
    ev = inbound_event_fixture(ep)
    {:ok, _} = Inbound.replay_event(scope, ev.id)
    {:ok, _} = Inbound.delete_endpoint(scope, ep.id)

    runs =
      Repo.all(
        from r in "runs",
          prefix: "pgflow",
          where: r.flow_slug == "audit_deliver",
          select: r.input
      )

    actions = Enum.map(runs, &get_in(&1, ["entry", "action"]))
    assert "inbound_webhook_endpoint.created" in actions
    assert "inbound_webhook_endpoint.secret_revealed" in actions
    assert "inbound_webhook_endpoint.secret_rotated" in actions
    assert "inbound_webhook_event.replayed" in actions
    assert "inbound_webhook_endpoint.deleted" in actions

    serialized = Jason.encode!(runs)
    refute serialized =~ ep.secret
    refute serialized =~ rotated.secret
  end
end
