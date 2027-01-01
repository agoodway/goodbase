defmodule GoodBase.Runtime.Production.Access.ApprovalsTest do
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import GoodBase.AccountsFixtures
  import GoodBase.TestEnv, only: [put_env_on_exit: 3]

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Accounts, Repo}
  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Runtime.Production.Access.Approvals
  alias GoodBase.Runtime.Production.Audit.Admission
  alias GoodBase.Runtime.Production.{Operator, Reads, Release}
  alias GoodBase.Runtime.Production.Storage.{AccessEvent, Approval}

  setup do
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    Admission.init()
    account = account_fixture()
    superadmin = superadmin_fixture()

    policy = [
      enabled: true,
      deployment: "test",
      policy_version: 3,
      accounts: [%{id: account.id, rules: []}]
    ]

    # Approvals read the policy the running generation booted with.
    put_env_on_exit(:goodbase_runtime, GoodBase.Runtime.Production, policy)

    put_env_on_exit(:goodbase_runtime, Release,
      trusted_tls: true,
      release_id: "test",
      cursor_key: :crypto.strong_rand_bytes(32)
    )

    {:ok, :applied} = Operator.provision(policy, :absent)
    start_supervised!(Release)
    eventually(fn -> Process.whereis(Reads) end)

    %{
      account: account,
      superadmin: superadmin,
      scope: Scope.for_user(superadmin),
      grant: login(superadmin)
    }
  end

  defp login(user, scopes \\ ["api:read"]), do: oauth_access_fixture(user, scopes: scopes).grant

  # Provisioning records its own entry, so only the logins' entries count here.
  defp ledger do
    Repo.all(
      from(e in AccessEvent,
        where: e.operation in [:login_approved, :login_revoked],
        order_by: e.at
      )
    )
  end

  defp eventually(fun, n \\ 150)
  defp eventually(_, 0), do: flunk("Runtime did not start")
  defp eventually(fun, n), do: fun.() || (Process.sleep(20) && eventually(fun, n - 1))

  test "approves a login for an hour, renews it, and records who approved and revoked", c do
    other = superadmin_fixture()
    assert {:ok, first} = Approvals.approve(c.scope, c.grant.id, c.account.id)
    assert DateTime.diff(first.expires_at, first.approved_at) == 3_600
    assert abs(DateTime.diff(first.approved_at, DateTime.utc_now())) <= 2

    early = DateTime.add(first.approved_at, -600)
    Repo.update_all(Approval, set: [approved_at: early, expires_at: DateTime.add(early, 700)])
    assert {:ok, _} = Approvals.approve(Scope.for_user(other), c.grant.id, c.account.id)
    assert [%{approved_by: by, expires_at: until}] = Repo.all(Approval)
    assert by == other.id
    refute DateTime.before?(until, first.expires_at)

    assert {:ok, _} = Approvals.revoke(c.scope, c.grant.id, c.account.id)
    assert Repo.all(Approval) == []
    assert {:error, :not_found} = Approvals.revoke(c.scope, c.grant.id, c.account.id)

    events = ledger()

    assert Enum.map(events, &{&1.operation, &1.user_id}) == [
             login_approved: c.superadmin.id,
             login_approved: other.id,
             login_revoked: c.superadmin.id
           ]

    for event <- events do
      assert %{actor: :human, deployment: "test", generation: 3} = event
      assert {event.account_id, event.grant_id} == {c.account.id, c.grant.id}
    end
  end

  test "only a current superadmin acting as themselves can approve or revoke", c do
    {:ok, _} = Approvals.approve(c.scope, c.grant.id, c.account.id)
    person = user_fixture()
    demoted = superadmin_fixture()
    {:ok, _} = Accounts.set_superadmin(demoted, false)

    for scope <- [
          nil,
          Scope.for_user(person),
          Scope.for_user(%{person | superadmin: true}),
          Scope.for_user(demoted),
          %{c.scope | impersonator: person},
          %{c.scope | admin_api_key: %{cross_account: true}}
        ],
        change <- [&Approvals.approve/3, &Approvals.revoke/3] do
      assert {:error, :forbidden} = change.(scope, c.grant.id, c.account.id)
    end

    assert [_] = Repo.all(Approval)
    assert length(ledger()) == 1
  end

  test "only a live, read-only login of a superadmin can be approved", c do
    ended = login(c.superadmin)
    Repo.update!(Ecto.Changeset.change(ended, revoked_at: DateTime.utc_now()))
    owner = user_fixture()
    {:ok, _} = Accounts.create_account_with_owner(%{name: "Own"}, owner)

    for grant <- [
          login(owner).id,
          login(c.superadmin, ["api:read", "api:write"]).id,
          ended.id,
          Ecto.UUID.generate()
        ] do
      assert {:error, :not_superadmin_login} = Approvals.approve(c.scope, grant, c.account.id)
    end

    assert {:error, :not_found} = Approvals.approve(c.scope, "nope", c.account.id)
    assert Repo.all(Approval) == []
    assert ledger() == []
  end

  test "only an active recorded account can be named, while Runtime is on", c do
    assert {:error, :not_recorded} =
             Approvals.approve(c.scope, c.grant.id, account_fixture().id)

    suspended = Repo.update!(Ecto.Changeset.change(c.account, status: :suspended))
    assert {:error, :not_recorded} = Approvals.approve(c.scope, c.grant.id, c.account.id)
    Repo.update!(Ecto.Changeset.change(suspended, status: :active))

    # Configuration changed after boot is never read. A stopped generation is.
    Application.put_env(:goodbase_runtime, GoodBase.Runtime.Production, enabled: false)
    assert {:ok, _} = Approvals.approve(c.scope, c.grant.id, c.account.id)
    stop_supervised!(Release)
    assert {:error, :disabled} = Approvals.approve(c.scope, c.grant.id, c.account.id)
    assert {:error, :disabled} = Approvals.revoke(c.scope, c.grant.id, c.account.id)
    assert [_] = Repo.all(Approval)
  end

  @tag capture_log: true
  test "a change that cannot be recorded does not happen", c do
    {:ok, _} = Approvals.approve(c.scope, c.grant.id, c.account.id)
    second = login(Repo.get!(User, c.superadmin.id))

    Repo.query!(
      "ALTER TABLE runtime_access_events ADD CONSTRAINT refuse CHECK (operation NOT LIKE 'login%') NOT VALID"
    )

    assert {:error, :audit_unavailable} = Approvals.approve(c.scope, second.id, c.account.id)
    assert {:error, :audit_unavailable} = Approvals.revoke(c.scope, c.grant.id, c.account.id)
    assert [%{grant_id: id}] = Repo.all(Approval)
    assert id == c.grant.id
  end

  test "approving removes approvals that have ended", c do
    {:ok, _} = Approvals.approve(c.scope, c.grant.id, c.account.id)
    past = DateTime.add(DateTime.utc_now(:second), -10)
    Repo.update_all(Approval, set: [approved_at: DateTime.add(past, -60), expires_at: past])
    second = login(c.superadmin)
    {:ok, _} = Approvals.approve(c.scope, second.id, c.account.id)
    assert [%{grant_id: id}] = Repo.all(Approval)
    assert id == second.id
  end
end
