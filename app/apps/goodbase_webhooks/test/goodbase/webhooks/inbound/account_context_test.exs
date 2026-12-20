defmodule GoodBase.Webhooks.Inbound.AccountContextTest do
  use GoodBase.DataCase, async: false

  import Ecto.Query
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBase.InboundWebhooksFixtures
  import GoodBase.WebhooksFixtures

  alias GoodBase.{Accounts, Authorization, Repo}
  alias GoodBase.Accounts.{Impersonation, Scope}
  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.Endpoint

  defmodule UnannotatedCtxHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "unannotated_ctx",
      name: "Unannotated Ctx"

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule InstallOnlyCtxHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "install_only_ctx",
      name: "Install Only Ctx",
      scope: :installation

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule AccountOnlyCtxHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "account_only_ctx",
      name: "Account Only Ctx",
      scope: :account

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule ConfigurableAccountCtxHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "configurable_acct_ctx",
      name: "Configurable Account Ctx",
      scope: :account,
      verifier: :configurable

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule BothCtxHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "both_ctx",
      name: "Both Ctx",
      scope: :both

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule WithdrawnAcctOnlyHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "account_only_ctx",
      name: "Account Only Ctx (Withdrawn)",
      scope: :installation

    @impl true
    def handle_event(_event), do: :ok
  end

  @all_handlers [
    GoodBase.Webhooks.Inbound.Example,
    UnannotatedCtxHandler,
    InstallOnlyCtxHandler,
    AccountOnlyCtxHandler,
    ConfigurableAccountCtxHandler,
    BothCtxHandler
  ]

  setup do
    prev = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: @all_handlers)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
        val -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, val)
      end
    end)

    account_a = account_fixture()
    account_b = account_fixture()
    superadmin = superadmin_fixture()

    owner_a = user_fixture()
    account_user_fixture(owner_a, account_a, :owner)
    admin_a = user_fixture()
    account_user_fixture(admin_a, account_a, :admin)
    member_a = user_fixture()
    account_user_fixture(member_a, account_a, :member)

    viewer_a = scope_with_permissions(account_a, ["inbound_webhooks:view"])

    manager_a =
      scope_with_permissions(account_a, ["inbound_webhooks:view", "inbound_webhooks:manage"])

    outbound_only_a = scope_with_permissions(account_a, ["webhooks:view", "webhooks:manage"])

    manager_b =
      scope_with_permissions(account_b, ["inbound_webhooks:view", "inbound_webhooks:manage"])

    %{
      account_a: account_a,
      account_b: account_b,
      superadmin_scope: Scope.for_user(superadmin),
      owner_a_user: owner_a,
      owner_a: account_scope_fixture(owner_a, account_a),
      admin_a: account_scope_fixture(admin_a, account_a),
      member_a: account_scope_fixture(member_a, account_a),
      viewer_a: viewer_a,
      manager_a: manager_a,
      outbound_only_a: outbound_only_a,
      manager_b: manager_b
    }
  end

  defp runs_count do
    Repo.aggregate(
      from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
      :count
    )
  end

  test "enforces handler scope on catalog listing and creation for account and installation", %{
    manager_a: scope_a,
    superadmin_scope: sa_scope
  } do
    {:ok, acct_handlers} = Inbound.list_account_handlers(scope_a)
    acct_keys = Enum.map(acct_handlers, & &1.key)
    assert "account_only_ctx" in acct_keys
    assert "both_ctx" in acct_keys
    assert "example" in acct_keys
    refute "unannotated_ctx" in acct_keys
    refute "install_only_ctx" in acct_keys

    {:ok, install_handlers} = Inbound.list_handlers(sa_scope)
    install_keys = Enum.map(install_handlers, & &1.key)
    assert "unannotated_ctx" in install_keys
    assert "install_only_ctx" in install_keys
    assert "both_ctx" in install_keys
    refute "account_only_ctx" in install_keys
    refute "configurable_acct_ctx" in install_keys

    # Account cannot select unannotated or :installation-only handlers.
    for key <- ["unannotated_ctx", "install_only_ctx"] do
      assert {:error, changeset} =
               Inbound.create_account_endpoint(scope_a, %{name: "No", handler: key})

      assert errors_on(changeset)[:handler]
    end

    # Installation cannot select :account-only handler.
    assert {:error, changeset} =
             Inbound.create_endpoint(sa_scope, %{name: "No", handler: "account_only_ctx"})

    assert errors_on(changeset)[:handler]

    # :both works on both.
    assert {:ok, acct_ep} =
             Inbound.create_account_endpoint(scope_a, %{name: "Acct Both", handler: "both_ctx"})

    assert acct_ep.account_id == scope_a.account.id

    assert {:ok, install_ep} =
             Inbound.create_endpoint(sa_scope, %{name: "Install Both", handler: "both_ctx"})

    assert install_ep.account_id == nil
  end

  test "ownership, handler, and token are fixed and cannot be assigned or transferred to B", %{
    account_a: account_a,
    account_b: account_b,
    manager_a: scope_a
  } do
    {:ok, ep} =
      Inbound.create_account_endpoint(scope_a, %{
        "name" => "Original",
        "handler" => "account_only_ctx",
        "account_id" => account_b.id,
        "token" => "whin_forged"
      })

    assert ep.account_id == account_a.id
    assert String.starts_with?(ep.token, "whin_")
    refute ep.token == "whin_forged"

    {:ok, updated} =
      Inbound.update_account_endpoint(scope_a, ep.id, %{
        "name" => "Renamed",
        "account_id" => account_b.id,
        "handler" => "both_ctx",
        "token" => "whin_other"
      })

    assert updated.name == "Renamed"
    assert updated.account_id == account_a.id
    assert updated.handler == "account_only_ctx"
    assert updated.token == ep.token
  end

  test "isolates accounts A, B, and installation-wide records across lists, filters, pagination, and writes",
       %{
         account_a: account_a,
         account_b: account_b,
         manager_a: scope_a,
         superadmin_scope: sa_scope
       } do
    ep_a = inbound_endpoint_fixture(account_id: account_a.id, handler: "both_ctx", name: "A Ep")
    ep_b = inbound_endpoint_fixture(account_id: account_b.id, handler: "both_ctx", name: "B Ep")
    ep_inst = inbound_endpoint_fixture(account_id: nil, handler: "both_ctx", name: "Inst Ep")

    t1 = DateTime.add(DateTime.utc_now(), -30)
    t2 = DateTime.add(DateTime.utc_now(), -20)
    t3 = DateTime.add(DateTime.utc_now(), -10)

    ev_a =
      inbound_event_fixture(ep_a, received_at: t1, event_type: "shared:type", status: :failed)

    ev_b =
      inbound_event_fixture(ep_b, received_at: t2, event_type: "shared:type", status: :failed)

    ev_inst =
      inbound_event_fixture(ep_inst, received_at: t3, event_type: "shared:type", status: :failed)

    # Lists return only own records.
    {:ok, list_a} = Inbound.list_account_endpoints(scope_a)
    assert Enum.map(list_a, & &1.id) == [ep_a.id]

    {:ok, list_sa} = Inbound.list_endpoints(sa_scope)
    assert Enum.map(list_sa, & &1.id) == [ep_inst.id]

    {:ok, %{events: events_a}} = Inbound.list_account_events(scope_a)
    assert Enum.map(events_a, & &1.id) == [ev_a.id]

    # Filtering by B's or installation's endpoint_id or after cursor returns empty.
    for foreign_ep <- [ep_b, ep_inst] do
      {:ok, %{events: filtered, next_after: next}} =
        Inbound.list_account_events(scope_a, endpoint_id: foreign_ep.id)

      assert filtered == []
      assert next == nil
    end

    for foreign_ev <- [ev_b, ev_inst] do
      {:ok, %{events: paged, next_after: next}} =
        Inbound.list_account_events(scope_a, after: foreign_ev.id)

      assert paged == []
      assert next == nil
    end

    # Direct reads and mutations on B's and installation's IDs return :not_found with zero side effects.
    runs_before = runs_count()

    for {foreign_ep, foreign_ev} <- [{ep_b, ev_b}, {ep_inst, ev_inst}] do
      assert Inbound.get_account_endpoint(scope_a, foreign_ep.id) == {:error, :not_found}

      assert Inbound.update_account_endpoint(scope_a, foreign_ep.id, %{name: "Hacked"}) ==
               {:error, :not_found}

      assert Inbound.disable_account_endpoint(scope_a, foreign_ep.id) == {:error, :not_found}
      assert Inbound.enable_account_endpoint(scope_a, foreign_ep.id) == {:error, :not_found}
      assert Inbound.delete_account_endpoint(scope_a, foreign_ep.id) == {:error, :not_found}
      assert Inbound.reveal_account_secret(scope_a, foreign_ep.id) == {:error, :not_found}
      assert Inbound.rotate_account_secret(scope_a, foreign_ep.id) == {:error, :not_found}
      assert Inbound.get_account_event(scope_a, foreign_ev.id) == {:error, :not_found}
      assert Inbound.replay_account_event(scope_a, foreign_ev.id) == {:error, :not_found}

      reloaded = Repo.get!(Endpoint, foreign_ep.id)
      assert reloaded.name == foreign_ep.name
      assert reloaded.enabled == true
      assert reloaded.secret == foreign_ep.secret
    end

    assert runs_count() == runs_before

    # Superadmin API still excludes A's and B's records.
    {:ok, %{events: sa_events}} = Inbound.list_events(sa_scope)
    assert Enum.map(sa_events, & &1.id) == [ev_inst.id]
    assert Inbound.get_endpoint(sa_scope, ep_a.id) == {:error, :not_found}
    assert Inbound.get_event(sa_scope, ev_a.id) == {:error, :not_found}
  end

  test "enforces view/manage permissions, Owner/Admin/Member defaults, outbound separation, and revocation",
       %{
         account_a: account_a,
         owner_a: owner_a,
         admin_a: admin_a,
         member_a: member_a,
         viewer_a: viewer_a,
         outbound_only_a: outbound_only_a
       } do
    # Owner and Admin have full access by default; Member has neither.
    assert {:ok, _} = Inbound.list_account_handlers(owner_a)

    assert {:ok, ep} =
             Inbound.create_account_endpoint(admin_a, %{name: "Admin Ep", handler: "both_ctx"})

    ev = inbound_event_fixture(ep)

    assert Inbound.list_account_handlers(member_a) == {:error, :unauthorized}
    assert Inbound.list_account_endpoints(member_a) == {:error, :unauthorized}

    # Outbound-only grants cannot access inbound endpoints or events.
    assert Inbound.list_account_handlers(outbound_only_a) == {:error, :unauthorized}
    assert Inbound.list_account_endpoints(outbound_only_a) == {:error, :unauthorized}
    assert Inbound.get_account_endpoint(outbound_only_a, ep.id) == {:error, :unauthorized}
    assert Inbound.list_account_events(outbound_only_a) == {:error, :unauthorized}
    assert Inbound.get_account_event(outbound_only_a, ev.id) == {:error, :unauthorized}

    assert Inbound.create_account_endpoint(outbound_only_a, %{name: "X", handler: "both_ctx"}) ==
             {:error, :unauthorized}

    # View-only member can read handlers, endpoints, and events, but cannot mutate, reveal, rotate, or replay.
    assert {:ok, _} = Inbound.list_account_handlers(viewer_a)
    assert {:ok, [_]} = Inbound.list_account_endpoints(viewer_a)
    assert {:ok, _} = Inbound.get_account_endpoint(viewer_a, ep.id)
    assert {:ok, %{events: [_]}} = Inbound.list_account_events(viewer_a)
    assert {:ok, _} = Inbound.get_account_event(viewer_a, ev.id)

    assert Inbound.create_account_endpoint(viewer_a, %{name: "No", handler: "both_ctx"}) ==
             {:error, :unauthorized}

    assert Inbound.update_account_endpoint(viewer_a, ep.id, %{name: "No"}) ==
             {:error, :unauthorized}

    assert Inbound.disable_account_endpoint(viewer_a, ep.id) == {:error, :unauthorized}
    assert Inbound.delete_account_endpoint(viewer_a, ep.id) == {:error, :unauthorized}
    assert Inbound.reveal_account_secret(viewer_a, ep.id) == {:error, :unauthorized}
    assert Inbound.rotate_account_secret(viewer_a, ep.id) == {:error, :unauthorized}
    assert Inbound.replay_account_event(viewer_a, ev.id) == {:error, :unauthorized}

    # Revoking permission denies subsequent calls even with a stale loaded Scope.
    revoked_user = user_fixture()
    revoked_au = account_user_fixture(revoked_user, account_a, nil)

    custom_role =
      role_fixture(account_a, permissions: ["inbound_webhooks:view", "inbound_webhooks:manage"])

    :ok = assign_role(revoked_au, custom_role)
    stale_scope = account_scope_fixture(revoked_user, account_a)
    assert {:ok, _} = Inbound.get_account_endpoint(stale_scope, ep.id)

    # Remove all permissions from the role.
    {:ok, _} = Authorization.update_role(owner_a, custom_role.id, %{permissions: []})

    assert Inbound.list_account_endpoints(stale_scope) == {:error, :unauthorized}
    assert Inbound.get_account_endpoint(stale_scope, ep.id) == {:error, :unauthorized}
    assert Inbound.reveal_account_secret(stale_scope, ep.id) == {:error, :unauthorized}
    assert Inbound.replay_account_event(stale_scope, ev.id) == {:error, :unauthorized}
  end

  test "refuses create, reveal, rotate, and verifier changes while impersonating, while allowing non-secret updates and replay",
       %{account_a: account_a, owner_a_user: owner_a_user, owner_a: owner_a} do
    target =
      member_with_permissions(account_a, ["inbound_webhooks:view", "inbound_webhooks:manage"])

    token_id = Accounts.session_token_id(Accounts.generate_user_session_token(owner_a_user))

    {:ok, row} =
      Impersonation.start(owner_a, target.id, session_token_id: token_id)

    {:ok, impersonator, target_au} = Impersonation.check(row, owner_a_user)

    {:ok, imp_scope} =
      Scope.for_user(owner_a_user)
      |> Scope.impersonate(target_au.user, impersonator)
      |> Authorization.load_scope(account_a)

    {:ok, ep} =
      Inbound.create_account_endpoint(owner_a, %{
        name: "Configurable",
        handler: "configurable_acct_ctx",
        auth_type: :bearer
      })

    ev = inbound_event_fixture(ep)

    assert Inbound.create_account_endpoint(imp_scope, %{name: "No", handler: "both_ctx"}) ==
             {:error, :unauthorized}

    assert Inbound.reveal_account_secret(imp_scope, ep.id) == {:error, :unauthorized}
    assert Inbound.rotate_account_secret(imp_scope, ep.id) == {:error, :unauthorized}

    assert Inbound.update_account_endpoint(imp_scope, ep.id, %{
             auth_type: :header_secret,
             auth_config: %{"header" => "x-tok"}
           }) == {:error, :unauthorized}

    # Non-verifier updates, toggle, and replay still succeed.
    assert {:ok, updated} = Inbound.update_account_endpoint(imp_scope, ep.id, %{name: "Renamed"})
    assert updated.name == "Renamed"
    assert {:ok, disabled} = Inbound.disable_account_endpoint(imp_scope, ep.id)
    assert disabled.enabled == false
    assert {:ok, _} = Inbound.replay_account_event(imp_scope, ev.id)
  end

  test "withdrawn account handler keeps endpoint visible and deletable but refuses replay", %{
    manager_a: scope_a
  } do
    {:ok, ep} =
      Inbound.create_account_endpoint(scope_a, %{
        name: "Will Withdraw",
        handler: "account_only_ctx"
      })

    ev = inbound_event_fixture(ep)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [WithdrawnAcctOnlyHandler]
    )

    assert {:ok, [found]} = Inbound.list_account_endpoints(scope_a)
    assert found.id == ep.id
    assert {:ok, _} = Inbound.get_account_endpoint(scope_a, ep.id)

    before = runs_count()
    assert Inbound.replay_account_event(scope_a, ev.id) == {:error, :handler_ineligible}
    assert runs_count() == before

    assert {:ok, _} = Inbound.delete_account_endpoint(scope_a, ep.id)
    assert Inbound.get_account_endpoint(scope_a, ep.id) == {:error, :not_found}
  end

  test "audits account mutations and secret operations without recording secret values", %{
    manager_a: scope_a
  } do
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

    {:ok, ep} =
      Inbound.create_account_endpoint(scope_a, %{name: "Audit Acct", handler: "both_ctx"})

    {:ok, _} = Inbound.update_account_endpoint(scope_a, ep.id, %{name: "Audit Renamed"})
    {:ok, _} = Inbound.disable_account_endpoint(scope_a, ep.id)
    {:ok, _} = Inbound.enable_account_endpoint(scope_a, ep.id)
    {:ok, _} = Inbound.reveal_account_secret(scope_a, ep.id)
    {:ok, rotated} = Inbound.rotate_account_secret(scope_a, ep.id)
    ev = inbound_event_fixture(ep)
    {:ok, _} = Inbound.replay_account_event(scope_a, ev.id)
    {:ok, _} = Inbound.delete_account_endpoint(scope_a, ep.id)

    runs =
      Repo.all(
        from r in "runs",
          prefix: "pgflow",
          where: r.flow_slug == "audit_deliver",
          select: r.input
      )

    actions = Enum.map(runs, &get_in(&1, ["entry", "action"]))
    assert "inbound_webhook_endpoint.created" in actions
    assert "inbound_webhook_endpoint.updated" in actions
    assert "inbound_webhook_endpoint.disabled" in actions
    assert "inbound_webhook_endpoint.enabled" in actions
    assert "inbound_webhook_endpoint.secret_revealed" in actions
    assert "inbound_webhook_endpoint.secret_rotated" in actions
    assert "inbound_webhook_event.replayed" in actions
    assert "inbound_webhook_endpoint.deleted" in actions

    serialized = Jason.encode!(runs)
    refute serialized =~ ep.secret
    refute serialized =~ rotated.secret
  end
end
