defmodule GoodBase.Webhooks.Inbound.AccountGrantsTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBase.InboundWebhooksFixtures
  import GoodBase.WebhooksFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBase.Repo
  alias GoodBase.ServiceAccounts
  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.{Endpoint, Grant}

  defmodule ContactAction do
    use Jido.Action, name: "grant_contact", description: "Create a contact", schema: []

    use GoodBase.Webhooks.Inbound.Action,
      key: "grant_contact",
      scope: :account,
      verifier: :bearer,
      permissions: ["fixture:view"]

    @impl Jido.Action
    def run(_params, _context), do: {:ok, %{}}
  end

  defmodule LegacyHandler do
    use GoodBase.Webhooks.Inbound.Handler, key: "grant_legacy", name: "Legacy", scope: :both

    @impl true
    def handle_event(_event), do: :ok
  end

  @delegator [
    "inbound_webhooks:view",
    "inbound_webhooks:manage",
    "service_accounts:view",
    "service_accounts:delegate",
    "fixture:view"
  ]

  setup do
    prev_inbound = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
    prev_services = Application.get_env(:goodbase, ServiceAccounts)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [ContactAction, LegacyHandler]
    )

    Application.put_env(
      :goodbase,
      ServiceAccounts,
      Keyword.put(prev_services || [], :safe_permissions, ["fixture:view"])
    )

    on_exit(fn ->
      restore(:goodbase_webhooks, GoodBase.Webhooks.Inbound, prev_inbound)
      restore(:goodbase, ServiceAccounts, prev_services)
    end)

    account = account_fixture()
    owner = user_fixture()
    account_user_fixture(owner, account, :owner)

    %{
      account: account,
      owner: account_scope_fixture(owner, account),
      service: inbound_service_account_fixture(account.id, permissions: ["fixture:view"])
    }
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)

  defp create(scope, service_id) do
    Inbound.create_account_endpoint(scope, %{
      "name" => "CRM",
      "handler" => "grant_contact",
      "service_account_id" => service_id
    })
  end

  defp endpoint(id), do: Repo.get!(Endpoint, id)
  defp count, do: Repo.aggregate(Endpoint, :count)

  test "creating an action endpoint binds a fresh grant with the action's exact ceiling", ctx do
    assert {:ok, ep} = create(ctx.owner, ctx.service.id)
    grant = Repo.get!(Grant, endpoint(ep.id).current_grant_id)

    assert grant.service_account_id == ctx.service.id
    assert grant.service_account_generation == ctx.service.generation
    assert grant.permissions == ["fixture:view"]
    assert grant.handler == "grant_contact"
    assert grant.created_by_id == ctx.owner.user.id
    assert endpoint(ep.id).enabled
  end

  test "the service account attribute is required for actions and rejected elsewhere", ctx do
    assert {:error, cs} = create(ctx.owner, nil)
    assert errors_on(cs)[:service_account_id]

    assert {:error, cs} =
             Inbound.create_account_endpoint(ctx.owner, %{
               "name" => "Legacy",
               "handler" => "grant_legacy",
               "service_account_id" => ctx.service.id
             })

    assert errors_on(cs)[:service_account_id]

    assert {:error, cs} =
             Inbound.create_endpoint(Scope.for_user(superadmin_fixture()), %{
               "name" => "Installation",
               "handler" => "grant_legacy",
               "service_account_id" => ctx.service.id
             })

    assert errors_on(cs)[:service_account_id]
    assert count() == 0
  end

  test "a permission offered only to credentials does not let a handler run", ctx do
    assert {:ok, [_]} = Inbound.list_account_grant_candidates(ctx.owner, "grant_contact")

    config = Application.get_env(:goodbase, ServiceAccounts)

    Application.put_env(
      :goodbase,
      ServiceAccounts,
      Keyword.merge(config, safe_permissions: [], external_permissions: ["fixture:view"])
    )

    assert "fixture:view" in ServiceAccounts.external_permissions()
    assert {:ok, []} = Inbound.list_account_grant_candidates(ctx.owner, "grant_contact")
    assert {:error, :unauthorized} = create(ctx.owner, ctx.service.id)
    assert count() == 0
  end

  test "binding is denied for each missing member or service account permission", ctx do
    for missing <- @delegator -- ["inbound_webhooks:view"] do
      scope = scope_with_permissions(ctx.account, @delegator -- [missing])
      assert {:error, :unauthorized} = create(scope, ctx.service.id), "without #{missing}"
    end

    no_perm = inbound_service_account_fixture(ctx.account.id)

    suspended =
      inbound_service_account_fixture(ctx.account.id,
        status: :suspended,
        permissions: ["fixture:view"]
      )

    other = inbound_service_account_fixture(account_fixture().id, permissions: ["fixture:view"])

    assert {:error, :unauthorized} = create(ctx.owner, no_perm.id)
    assert {:error, :invalid_service_account} = create(ctx.owner, suspended.id)
    assert {:error, :invalid_service_account} = create(ctx.owner, other.id)
    assert {:error, :invalid_service_account} = create(ctx.owner, "not-a-uuid")
    assert count() == 0
  end

  test "a member who may delegate but not manage service accounts can bind", ctx do
    scope = scope_with_permissions(ctx.account, @delegator)
    refute "service_accounts:manage" in @delegator
    assert {:ok, _} = create(scope, ctx.service.id)
  end

  test "rebinding moves the pointer and keeps earlier grants, failures change nothing", ctx do
    {:ok, ep} = create(ctx.owner, ctx.service.id)
    first = endpoint(ep.id).current_grant_id

    other = inbound_service_account_fixture(ctx.account.id, permissions: ["fixture:view"])
    assert {:ok, second} = Inbound.bind_account_endpoint(ctx.owner, ep.id, other.id)
    assert endpoint(ep.id).current_grant_id == second.id
    assert Grant.active?(Repo.get!(Grant, first))

    bad = inbound_service_account_fixture(ctx.account.id)
    assert {:error, :unauthorized} = Inbound.bind_account_endpoint(ctx.owner, ep.id, bad.id)
    assert endpoint(ep.id).current_grant_id == second.id

    {:ok, grants} = Inbound.list_account_grants(ctx.owner, ep.id)
    assert Enum.map(grants, & &1.id) |> Enum.sort() == Enum.sort([first, second.id])

    legacy = inbound_endpoint_fixture(account_id: ctx.account.id, handler: "grant_legacy")

    assert {:error, :not_an_action} =
             Inbound.bind_account_endpoint(ctx.owner, legacy.id, ctx.service.id)

    # Another account's manager cannot touch this endpoint.
    other_owner = user_fixture()
    other_account = account_fixture()
    account_user_fixture(other_owner, other_account, :owner)
    outsider = account_scope_fixture(other_owner, other_account)
    assert {:error, :not_found} = Inbound.bind_account_endpoint(outsider, ep.id, ctx.service.id)
  end

  test "revocation is per grant, idempotent and disables intake only for the current one", ctx do
    {:ok, ep} = create(ctx.owner, ctx.service.id)
    old = endpoint(ep.id).current_grant_id
    {:ok, current} = Inbound.bind_account_endpoint(ctx.owner, ep.id, ctx.service.id)

    # A second endpoint sharing the service account is unaffected throughout.
    {:ok, sibling} = create(ctx.owner, ctx.service.id)

    assert {:error, :invalid_reason} = Inbound.revoke_account_grant(ctx.owner, ep.id, old, " ")
    assert {:ok, revoked} = Inbound.revoke_account_grant(ctx.owner, ep.id, old, "rotated")
    assert revoked.revoke_reason == "rotated"
    assert endpoint(ep.id).enabled

    assert {:ok, again} = Inbound.revoke_account_grant(ctx.owner, ep.id, old, "again")
    assert again.revoked_at == revoked.revoked_at
    assert again.revoke_reason == "rotated"

    assert {:ok, _} = Inbound.revoke_account_grant(ctx.owner, ep.id, current.id, "leaked")
    refute endpoint(ep.id).enabled
    assert {:error, :grant_required} = Inbound.enable_account_endpoint(ctx.owner, ep.id)

    assert {:error, :grant_required} =
             Inbound.update_account_endpoint(ctx.owner, ep.id, %{"enabled" => true})

    refute endpoint(ep.id).enabled

    {:ok, fresh} = Inbound.bind_account_endpoint(ctx.owner, ep.id, ctx.service.id)
    refute endpoint(ep.id).enabled
    assert {:ok, _} = Inbound.enable_account_endpoint(ctx.owner, ep.id)

    # Revoking an old grant again never disables the fresh binding.
    assert {:ok, _} = Inbound.revoke_account_grant(ctx.owner, ep.id, current.id, "again")
    assert endpoint(ep.id).enabled
    assert endpoint(ep.id).current_grant_id == fresh.id

    sib = endpoint(sibling.id)
    assert sib.enabled
    assert Grant.active?(Repo.get!(Grant, sib.current_grant_id))
  end

  test "revocation needs delegation but not the action's permissions", ctx do
    {:ok, ep} = create(ctx.owner, ctx.service.id)
    grant = endpoint(ep.id).current_grant_id

    manager = scope_with_permissions(ctx.account, ["inbound_webhooks:manage"])
    assert {:error, :unauthorized} = Inbound.revoke_account_grant(manager, ep.id, grant, "x")

    revoker =
      scope_with_permissions(ctx.account, ["inbound_webhooks:manage", "service_accounts:delegate"])

    assert {:ok, _} = Inbound.revoke_account_grant(revoker, ep.id, grant, "x")
  end

  test "credential and replay controls need the grant's delegation rights", ctx do
    {:ok, ep} = create(ctx.owner, ctx.service.id)
    grant_id = endpoint(ep.id).current_grant_id
    event = inbound_event_fixture(endpoint(ep.id), grant_id: grant_id)

    manager =
      scope_with_permissions(ctx.account, ["inbound_webhooks:view", "inbound_webhooks:manage"])

    assert {:error, :unauthorized} = Inbound.reveal_account_secret(manager, ep.id)
    assert {:error, :unauthorized} = Inbound.rotate_account_secret(manager, ep.id)
    assert {:error, :unauthorized} = Inbound.replay_account_event(manager, event.id)

    delegator = scope_with_permissions(ctx.account, @delegator)
    assert {:ok, _} = Inbound.reveal_account_secret(delegator, ep.id)
    assert {:ok, _} = Inbound.replay_account_event(delegator, event.id)

    {:ok, _} = Inbound.bind_account_endpoint(ctx.owner, ep.id, ctx.service.id)
    {:ok, _} = Inbound.revoke_account_grant(ctx.owner, ep.id, grant_id, "done")
    assert {:error, :grant_revoked} = Inbound.replay_account_event(ctx.owner, event.id)
  end

  defmodule DenyDelegatePolicy do
    @behaviour GoodBase.Authorization.Policy

    @impl true
    def authorize(_scope, "service_accounts:delegate", _resource), do: :deny
    def authorize(_scope, _permission, _resource), do: :continue
  end

  test "Authorization.Policy denials are enforced for binding, revocation and trigger controls",
       ctx do
    {:ok, ep} = create(ctx.owner, ctx.service.id)
    grant_id = endpoint(ep.id).current_grant_id
    event = inbound_event_fixture(endpoint(ep.id), grant_id: grant_id)

    prev_auth = Application.get_env(:goodbase, GoodBase.Authorization)

    Application.put_env(
      :goodbase,
      GoodBase.Authorization,
      Keyword.put(prev_auth || [], :policies, [DenyDelegatePolicy])
    )

    on_exit(fn -> restore(:goodbase, GoodBase.Authorization, prev_auth) end)

    assert {:error, :unauthorized} = create(ctx.owner, ctx.service.id)

    assert {:error, :unauthorized} =
             Inbound.bind_account_endpoint(ctx.owner, ep.id, ctx.service.id)

    assert {:error, :unauthorized} = Inbound.revoke_account_grant(ctx.owner, ep.id, grant_id, "x")
    assert {:error, :unauthorized} = Inbound.reveal_account_secret(ctx.owner, ep.id)
    assert {:error, :unauthorized} = Inbound.rotate_account_secret(ctx.owner, ep.id)
    assert {:error, :unauthorized} = Inbound.replay_account_event(ctx.owner, event.id)
  end

  test "admin API keys, retired grant permissions and unbound action endpoints fail closed on trigger controls",
       ctx do
    {:ok, ep} = create(ctx.owner, ctx.service.id)
    grant_id = endpoint(ep.id).current_grant_id
    event = inbound_event_fixture(endpoint(ep.id), grant_id: grant_id)

    admin_scope =
      Scope.with_admin_account(
        %Scope{
          user: superadmin_fixture(),
          admin_api_key: %{id: Ecto.UUID.generate(), cross_account: true}
        },
        ctx.account
      )

    assert {:error, :unauthorized} = Inbound.reveal_account_secret(admin_scope, ep.id)
    assert {:error, :unauthorized} = Inbound.rotate_account_secret(admin_scope, ep.id)
    assert {:error, :unauthorized} = Inbound.replay_account_event(admin_scope, event.id)

    # Retired catalog permission on a grant returns :unauthorized instead of raising ArgumentError.
    Repo.get!(Grant, grant_id)
    |> Ecto.Changeset.change(permissions: ["retired:permission"])
    |> Repo.update!()

    assert {:error, :unauthorized} = Inbound.reveal_account_secret(ctx.owner, ep.id)
    assert {:error, :unauthorized} = Inbound.rotate_account_secret(ctx.owner, ep.id)
    assert {:error, :unauthorized} = Inbound.replay_account_event(ctx.owner, event.id)

    # An unbound action endpoint still requires delegation rights to reveal or rotate its secret.
    unbound =
      inbound_endpoint_fixture(
        account_id: ctx.account.id,
        handler: "grant_contact",
        auth_type: :bearer,
        enabled: false
      )

    manager =
      scope_with_permissions(ctx.account, ["inbound_webhooks:view", "inbound_webhooks:manage"])

    assert {:error, :unauthorized} = Inbound.reveal_account_secret(manager, unbound.id)
    assert {:error, :unauthorized} = Inbound.rotate_account_secret(manager, unbound.id)
    assert {:ok, _} = Inbound.reveal_account_secret(ctx.owner, unbound.id)
  end
end
