defmodule GoodBase.Accounts.LifecycleTest do
  use GoodBase.DataCase, async: false
  use Mimic
  import GoodBase.AccountsFixtures
  alias GoodBase.{Accounts, Authorization, TestEnv}
  alias GoodBase.Accounts.{Account, Lifecycle, Scope}

  alias GoodBase.Hooks.Handler
  alias GoodBase.HooksFixtures.Invitation

  alias GoodBase.HooksFixtures.{
    Domain,
    FakeActivation,
    FakeAdmission,
    RecordingCallback,
    RecordingDelivery
  }

  defmodule Hooks do
    use GoodBase.Accounts.Lifecycle
    def before_set_account_status(_, _, _), do: {:error, :blocked}
    def before_unlock_member(_, _), do: {:error, :seat_limit_reached}
    def after_delete_account(_, _), do: {:error, :blocked}
    def after_delete_user(_, _), do: raise("cleanup failed")
    def before_invite_member(_, _, _), do: {:error, :seat_limit_reached}

    def after_create_account(account, _, _) do
      send(self(), {:created, account.id, Repo.in_transaction?()})
      {:error, :failed}
    end

    def after_delete_member(_, member) do
      send(self(), {:removed, member.id, Repo.in_transaction?()})
      :ok
    end
  end

  setup do
    previous = :persistent_term.get(GoodBase.Hooks)
    on_exit(fn -> :persistent_term.put(GoodBase.Hooks, previous) end)

    user = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Test"}, user)
    {:ok, scope} = Authorization.load_scope(Scope.for_user(user), account)

    events =
      for event <- [
            :user_confirmed,
            :user_email_updated,
            :admin_api_key_created,
            :admin_api_key_revoked,
            :account_created,
            :user_registered,
            :member_invited,
            :member_removed,
            :account_deleted,
            :user_deleted,
            :member_locked,
            :member_unlocked,
            :account_status_changed,
            :user_password_updated
          ],
          do: [:goodbase, :accounts, event]

    events = [[:goodbase, :operation, :stop] | events]
    id = make_ref()
    :ok = :telemetry.attach_many(id, events, &__MODULE__.handle_event/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
    %{scope: scope, account: account, user: user}
  end

  def handle_event([_, :operation, :stop], _, %{name: "members.invite", outcome: outcome}, pid),
    do: send(pid, {:invite_outcome, outcome})

  def handle_event([_, :operation, :stop], _, %{name: "members.remove"} = metadata, pid),
    do: send(pid, {:remove_event, metadata})

  def handle_event([_, _, event], _, metadata, pid),
    do: send(pid, {event, metadata, Repo.in_transaction?()})

  defmodule First do
    use GoodBase.Accounts.Lifecycle

    def before_invite_member(scope, email, opts) do
      send(self(), {:guard, :first, scope, email, opts, Repo.managed_transaction?()})
      :ok
    end
  end

  defmodule Last do
    use GoodBase.Accounts.Lifecycle

    def before_invite_member(_, _, _) do
      send(self(), {:guard, :last})
      :ok
    end
  end

  defmodule Broken do
    use GoodBase.Accounts.Lifecycle
    def before_invite_member(_, _, _), do: raise("invitation failed")
  end

  defp trace do
    {:messages, messages} = Process.info(self(), :messages)

    Enum.flat_map(messages, fn
      {:guard, :first, _, _, _, _} -> [:first]
      {:guard, :last} -> [:last]
      {:called, _, _, _, _} -> [:native]
      _ -> []
    end)
  end

  defp legacy do
    TestEnv.put_env_on_exit(:goodbase, :extra_lifecycle_hooks, [])

    TestEnv.merge_keyword_env(:goodbase, :extra_lifecycle_hooks,
      first: First,
      disabled: false,
      absent: nil
    )

    TestEnv.put_env_on_exit(:goodbase, Accounts, lifecycle_hooks: [Last])
    :ok = Lifecycle.validate!()
  end

  test "legacy invitation order, private arguments and committed effects", %{
    scope: scope,
    account: account
  } do
    legacy()
    admin = user_fixture()
    account_user_fixture(admin, account, :admin)

    TestEnv.put_env_on_exit(:goodbase, GoodBase.Audit,
      api_key: "sk_test",
      base_url: "https://goodaudit.test"
    )

    email = unique_user_email()
    role = Authorization.template_role(account.id, "member")
    ids = [role.id]
    assert {:ok, member} = Accounts.invite_user_to_account(scope, email, ids)
    assert trace() == [:first, :last]
    assert_received {:guard, :first, ^scope, ^email, [role_ids: ^ids], true}
    assert_received {:guard, :last}
    refute_received {:guard, :last}
    refute_received {:guard, :first, _, _, _, _}
    assert member.user.email == email
    assert Enum.map(Repo.preload(member, :roles).roles, & &1.id) == ids

    assert Enum.sort(notifications(account)) ==
             Enum.sort([{admin.id, "members:joined"}, {member.user_id, "members:added"}])

    assert [entry] = audits()
    assert entry["resource_id"] == member.id
    assert_received {:member_invited, metadata, false}

    assert metadata == %{
             account_id: account.id,
             account_user_id: member.id,
             user_id: member.user_id
           }

    refute_received {:member_invited, _, _}
  end

  defp notifications(account) do
    Repo.all(
      from n in GoodBase.Notifications.Notification,
        where: n.account_id == ^account.id,
        select: {n.user_id, n.kind}
    )
  end

  defp audits do
    Repo.all(
      from r in "runs", prefix: "pgflow", where: r.flow_slug == "audit_deliver", select: r.input
    )
    |> Enum.map(& &1["entry"])
    |> Enum.filter(&(&1["action"] == "member.invited"))
  end

  test "locked authorization and role validation precede guards", %{
    scope: scope,
    account: account
  } do
    legacy()
    email = unique_user_email()
    foreign = Authorization.template_role(account_fixture().id, "member")
    assert {:error, :not_found} = Accounts.invite_user_to_account(scope, email, [foreign.id])
    user = user_fixture()
    admin = account_user_fixture(user, account, :admin)
    stale = GoodBase.AuthorizationFixtures.account_scope_fixture(user, account)
    assert :ok = Accounts.delete_account_member(scope, admin.id)
    assert {:error, :unauthorized} = Accounts.invite_user_to_account(stale, email, [])
    assert_received {:invite_outcome, :rejected}
    member = user_fixture()
    account_user_fixture(member, account, :member)
    denied = GoodBase.AuthorizationFixtures.account_scope_fixture(member, account)
    assert {:error, :unauthorized} = Accounts.invite_user_to_account(denied, email, [])
    refute_received {:guard, :first, _, _, _, _}
    refute Accounts.get_user_by_email(email)
  end

  test "duplicate membership and malformed email are validation failures", %{scope: scope} do
    for email <- [scope.user.email, "invalid"] do
      assert {:error, %Ecto.Changeset{}} = Accounts.invite_user_to_account(scope, email, [])
      assert_received {:invite_outcome, :invalid}
    end
  end

  defmodule Missing do
    use GoodBase.Accounts.Lifecycle
    def before_invite_member(_, _, _), do: {:error, :not_found}
  end

  test "role validation and a hook veto return the same error but have distinct outcomes", %{
    scope: scope
  } do
    TestEnv.put_env_on_exit(:goodbase, Accounts, lifecycle_hooks: [Missing])
    email = unique_user_email()
    foreign = Authorization.template_role(account_fixture().id, "member")
    assert {:error, :not_found} = Accounts.invite_user_to_account(scope, email, [foreign.id])
    assert_received {:invite_outcome, :invalid}
    assert {:error, :not_found} = Accounts.invite_user_to_account(scope, email, [])
    assert_received {:invite_outcome, :unknown}
    refute Accounts.get_user_by_email(email)
  end

  defmodule KeepMember do
    use GoodBase.Accounts.Lifecycle
    def before_delete_member(_, _), do: {:error, :not_found}
  end

  test "member removal has one terminal event per outcome and names no member", %{
    scope: scope,
    account: account
  } do
    member_user = user_fixture()
    member = account_user_fixture(member_user, account, :member)
    kept_user = user_fixture()
    kept = account_user_fixture(kept_user, account, :member)
    denied = GoodBase.AuthorizationFixtures.account_scope_fixture(member_user, account)
    foreign = account_user_fixture(user_fixture(), account_fixture(), :member)
    picked = [member.id, member_user.id, member_user.email, kept.id, kept_user.id, foreign.id]

    cases = [
      {:rejected, {:error, :unauthorized},
       fn -> Accounts.delete_account_member(denied, kept.id) end},
      {:invalid, {:error, :not_found},
       fn -> Accounts.delete_account_member(scope, foreign.id) end},
      {:invalid, {:error, :not_found},
       fn -> Accounts.delete_account_member(scope, "not-a-uuid") end},
      {:invalid, {:error, :self},
       fn -> Accounts.delete_account_member(scope, scope.account_user.id) end},
      {:success, :ok, fn -> Accounts.delete_account_member(scope, member.id) end},
      {:unknown, {:error, :not_found},
       fn ->
         TestEnv.put_env_on_exit(:goodbase, Accounts, lifecycle_hooks: [KeepMember])
         Accounts.delete_account_member(scope, kept.id)
       end}
    ]

    for {outcome, result, call} <- cases do
      assert call.() == result
      assert_received {:remove_event, %{outcome: ^outcome, version: 1, revision: 1} = metadata}
      refute_received {:remove_event, _}
      for input <- picked, do: refute(inspect(metadata) =~ input)
    end

    refute Repo.reload(member)
    assert Repo.reload!(kept)
  end

  test "a direct invitation emits one terminal event for its own membership only", %{
    scope: scope,
    account: account,
    user: user
  } do
    {:ok, second} = Accounts.create_account_with_owner(%{name: "Second"}, user)
    {:ok, other} = Authorization.load_scope(Scope.for_user(user), second)
    id = make_ref()
    events = for phase <- [:start, :stop, :exception], do: [:goodbase, :operation, phase]
    config = {self(), scope, other}
    :ok = :telemetry.attach_many(id, events, &__MODULE__.match_invitation/4, config)
    on_exit(fn -> :telemetry.detach(id) end)

    assert {:ok, _} = Accounts.invite_user_to_account(scope, unique_user_email(), [])
    assert_received {:matched, :start, operation, true, false}
    assert_received {:matched, :stop, ^operation, true, false}
    refute_received {:matched, _, _, _, _}
    assert_received {:member_invited, %{account_id: account_id}, false}
    assert account_id == account.id

    assert {:error, :cancel} =
             Repo.transact(fn ->
               assert {:ok, _} = Accounts.invite_user_to_account(other, unique_user_email(), [])
               {:error, :cancel}
             end)

    assert_received {:matched, :start, operation, false, true}
    assert_received {:matched, :stop, ^operation, false, true}
    refute_received {:matched, _, _, _, _}
    assert_received {:invite_outcome, :success}
    assert_received {:invite_outcome, :success}
    refute_received {:invite_outcome, _}
    refute_received {:member_invited, _, _}
  end

  def match_invitation([_, _, phase], _, %{name: "members.invite"} = metadata, config) do
    {pid, first, second} = config

    [first, second] =
      for %{account: account, user: user, account_user: member} <- [first, second] do
        GoodBase.Instrumentation.current_scope_matches?(
          metadata.operation_id,
          account.id,
          user.id,
          member.id
        )
      end

    send(pid, {:matched, phase, metadata.operation_id, first, second})
  end

  test "later delivery failure does not change the invitation outcome", %{
    scope: scope,
    account: account
  } do
    assert {:ok, membership} = Accounts.invite_user_to_account(scope, unique_user_email(), [])
    stub(GoodBase.Mailer, :deliver, fn _ -> {:error, :offline} end)

    assert {:error, :offline} =
             Accounts.deliver_account_user_added_notification(membership, account, "/dashboard")

    assert Enum.any?(Accounts.list_account_members(account.id), &(&1.id == membership.id))
    assert_received {:invite_outcome, :success}
    refute_received {:invite_outcome, _}
  end

  test "legacy exceptions propagate before registration", %{scope: scope} do
    TestEnv.put_env_on_exit(:goodbase, Accounts, lifecycle_hooks: [Broken, Last])
    email = unique_user_email()

    assert_raise RuntimeError, "invitation failed", fn ->
      Accounts.invite_user_to_account(scope, email, [])
    end

    refute Accounts.get_user_by_email(email)
    refute_received {:guard, :last}
    refute_received {:member_invited, _, _}
  end

  defmodule Observer do
    @behaviour GoodBase.Hooks.Observer
    def handle(event, %{mode: :live}) do
      Phoenix.PubSub.broadcast(
        GoodBase.PubSub,
        "test:invitation:#{event.account_id}",
        {:observed, :live, event}
      )
    end

    def handle(event, %{mode: :durable}) do
      send(self(), {:observed, :durable, event})
      :ok
    end
  end

  defmodule IntentStore do
    @behaviour GoodBase.Hooks.Delivery
    def stage(event, targets, {pid, probe}) do
      probe.(event)

      for %{mode: :durable} = t <- targets do
        Repo.query!("INSERT INTO invitation_intents VALUES ($1, $2)", [event.id, t.handler_id])
      end

      RecordingDelivery.stage(event, targets, pid)
    end
  end

  defp install(account, probe \\ fn _ -> :ok end) do
    Repo.query!(
      "CREATE TEMP TABLE invitation_intents(event text, handler text, PRIMARY KEY(event,handler))"
    )

    :ok = Phoenix.PubSub.subscribe(GoodBase.PubSub, "test:invitation:#{account.id}")
    binding = FakeActivation.enable(account.id, "test.seats", ["seat", "live", "persist"])

    check = %Handler{
      kind: :check,
      key: "accounts.member.invite",
      version: 1,
      owner: {:plugin, "test.seats"},
      id: "seat",
      priority: -100,
      callback: RecordingCallback
    }

    event = %Handler{
      kind: :emit,
      key: "accounts.member.invited",
      version: 1,
      owner: check.owner,
      callback: Observer
    }

    handlers = [
      check,
      %{event | id: "live", mode: :live},
      %{event | id: "persist", mode: :durable}
    ]

    rt =
      Invitation.install!(
        admission: {FakeAdmission, handlers},
        activation: {FakeActivation, self()},
        delivery: {IntentStore, {self(), probe}}
      )

    {rt, binding}
  end

  test "staging sees assigned roles, both notifications and audit before commit", %{
    scope: scope,
    account: account
  } do
    admin = user_fixture()
    account_user_fixture(admin, account, :admin)
    role = Authorization.template_role(account.id, "member")

    TestEnv.put_env_on_exit(:goodbase, GoodBase.Audit,
      api_key: "sk_test",
      base_url: "https://goodaudit.test"
    )

    install(account, fn event ->
      assert Repo.managed_transaction?()
      member = Repo.get!(Accounts.AccountUser, event.data["account_user_id"])
      assert Enum.map(Repo.preload(member, :roles).roles, & &1.id) == [role.id]

      assert Enum.sort(notifications(account)) ==
               Enum.sort([{admin.id, "members:joined"}, {member.user_id, "members:added"}])

      assert [entry] = audits()
      assert entry["resource_id"] == member.id
      send(self(), {:staged, member.id})
    end)

    assert {:ok, %{id: id}} =
             Accounts.invite_user_to_account(scope, unique_user_email(), [role.id])

    assert_received {:staged, ^id}
    refute_received {:staged, _}
  end

  test "ordered private stage, then account-selected native check and one committed plan", %{
    scope: scope,
    account: account
  } do
    legacy()
    {rt, binding} = install(account)
    email = unique_user_email()
    me = self()

    assert {:ok, member} =
             Repo.transact(fn ->
               assert {:ok, member} = Accounts.invite_user_to_account(scope, email, [])
               refute_received {:committed, _, _}
               refute_received {:member_invited, _, _}
               {:ok, member}
             end)

    assert trace() == [:first, :last, :native]
    assert_received {:guard, :first, ^scope, ^email, [role_ids: []], true}
    assert_received {:guard, :last}
    assert_received {:called, ^me, %{binding: ^binding, context: %{scope: ^scope}}, data, true}
    assert data == %{}
    refute_received {:called, _, _, _, _}
    assert_received {:member_invited, _, false}
    refute_received {:member_invited, _, _}
    assert [:ok, :ok] = RecordingDelivery.drain(rt)
    assert_received {:observed, :live, event}
    assert_received {:observed, :durable, ^event}
    refute_received {:observed, _, _}
    assert event.account_id == account.id
    assert event.data == %{"account_user_id" => member.id, "user_id" => member.user_id}
    assert Repo.query!("SELECT * FROM invitation_intents").rows == [[event.id, "persist"]]
    assert [] = RecordingDelivery.drain(rt)
    other = account_fixture()
    account_user_fixture(scope.user, other, :owner)
    control = GoodBase.AuthorizationFixtures.account_scope_fixture(scope.user, other)
    assert {:ok, _} = Accounts.invite_user_to_account(control, unique_user_email(), [])
    refute_received {:called, _, _, _, _}
    refute_received {:committed, _, _}
  end

  test "legacy veto skips native, native veto keeps its reason", %{scope: scope, account: account} do
    TestEnv.put_env_on_exit(:goodbase, Accounts, lifecycle_hooks: [Hooks, Last])
    install(account)
    email = unique_user_email()

    assert {:error, :seat_limit_reached} =
             Lifecycle.run_hooks(:before_invite_member, [scope, email, [role_ids: []]])

    refute_received {:guard, :last}
    refute_received {:called, _, _, _, _}
    TestEnv.put_env_on_exit(:goodbase, Accounts, lifecycle_hooks: [])
    RecordingCallback.script("seat", {:error, :full})
    assert {:error, :full} = Accounts.invite_user_to_account(scope, email, [])
    assert_received {:invite_outcome, :unknown}
    assert_received {:called, _, _, _, true}
    refute Accounts.get_user_by_email(email)
    refute_received {:committed, _, _}
  end

  for failure <- [:rollback, :staging] do
    test "invitation effects roll back on #{failure}", %{scope: scope, account: account} do
      install(account)

      TestEnv.put_env_on_exit(:goodbase, GoodBase.Audit,
        api_key: "sk_test",
        base_url: "https://goodaudit.test"
      )

      email = unique_user_email()

      case unquote(failure) do
        :rollback ->
          assert {:error, :cancel} =
                   Repo.transact(fn ->
                     assert {:ok, _} = Accounts.invite_user_to_account(scope, email, [])
                     assert [_] = Repo.query!("SELECT * FROM invitation_intents").rows
                     assert [_] = audits()
                     {:error, :cancel}
                   end)

          assert_received {:invite_outcome, :success}

        :staging ->
          Process.put(:staging_failure, true)

          assert {:error, %GoodBase.Hooks.Error{code: :staging_failed}} =
                   Accounts.invite_user_to_account(scope, email, [])

          assert_received {:invite_outcome, :failed}
      end

      assert [] = Repo.query!("SELECT * FROM invitation_intents").rows
      assert [] = audits()
      assert [] = notifications(account)
      assert [_] = Accounts.list_account_members(account.id)
      refute Accounts.get_user_by_email(email)
      refute_received {:committed, _, _}
      refute_received {:observed, _, _}
      refute_received {:member_invited, _, _}
      refute_received {:user_registered, _, _}
    end
  end

  test "native checks see locked grants while legacy checks retain the caller scope", %{
    scope: scope,
    account: account
  } do
    legacy()
    install(account)
    owner = user_fixture()
    account_user_fixture(owner, account, :owner)
    actor = GoodBase.AuthorizationFixtures.account_scope_fixture(owner, account)
    admin = Authorization.template_role(account.id, "admin")
    assert {:ok, _} = Authorization.set_member_roles(actor, scope.account_user.id, [admin.id])
    assert scope.owner?

    RecordingCallback.script("seat", fn inv, _ ->
      if inv.context.scope.owner?, do: :ok, else: {:error, :seat_limit_reached}
    end)

    email = unique_user_email()
    assert {:error, :seat_limit_reached} = Accounts.invite_user_to_account(scope, email, [])
    assert_received {:guard, :first, ^scope, ^email, _, true}
    assert_received {:called, _, %{context: %{scope: fresh}}, _, true}
    assert {:ok, resolved} = Authorization.resolve(scope.user, account)
    assert fresh == Map.merge(scope, resolved)
    refute Accounts.get_user_by_email(email)
  end

  test "validation preserves the active native check and delivery", %{
    scope: scope,
    account: account
  } do
    install(account)
    assert :ok = Lifecycle.validate!()
    assert {:ok, _} = Accounts.invite_user_to_account(scope, unique_user_email(), [])
    assert_received {:called, _, _, _, true}
    assert_received {:committed, _, [_, _]}
  end

  test "replacing a snapshot during a check does not lose the current event", %{
    scope: scope,
    account: account
  } do
    install(account)

    RecordingCallback.script("seat", fn _, _ ->
      Invitation.install!([])
      :ok
    end)

    assert {:ok, member} = Accounts.invite_user_to_account(scope, unique_user_email(), [])
    assert_received {:committed, event, [_, _]}
    assert event.data["account_user_id"] == member.id
    assert {:ok, _} = Accounts.invite_user_to_account(scope, unique_user_email(), [])
    refute_received {:committed, _, _}
  end

  test "selection failures abort before user registration", %{scope: scope, account: account} do
    legacy()
    install(account)
    FakeActivation.fail()
    email = unique_user_email()

    assert {:error, %GoodBase.Hooks.Error{code: :selection_failed, key: "accounts.member.invite"}} =
             Accounts.invite_user_to_account(scope, email, [])

    assert_received {:invite_outcome, :failed}
    assert trace() == [:first, :last]
    refute Accounts.get_user_by_email(email)
    assert [_] = Accounts.list_account_members(account.id)
    assert [] = notifications(account)
    refute_received {:committed, _, _}
    refute_received {:user_registered, _, _}
    refute_received {:member_invited, _, _}
  end

  test "re-enabling a legacy callback cannot bypass overlap validation", %{scope: scope} do
    TestEnv.put_env_on_exit(:goodbase, :extra_lifecycle_hooks, first: false)

    Process.put(:handlers, [
      %Handler{
        kind: :check,
        key: "accounts.member.invite",
        version: 1,
        id: "bridge",
        callback: RecordingCallback,
        legacy: [{First, :before_invite_member}]
      }
    ])

    Invitation.install!(providers: [Domain])
    TestEnv.merge_keyword_env(:goodbase, :extra_lifecycle_hooks, first: First)
    assert_raise ArgumentError, ~r/overlaps lifecycle slot/, &Lifecycle.validate!/0

    assert_raise ArgumentError, ~r/overlaps lifecycle slot/, fn ->
      Accounts.invite_user_to_account(scope, unique_user_email(), [])
    end

    assert trace() == []
  end

  test "unscoped direct lifecycle calls use only the legacy group", %{account: account} do
    legacy()
    install(account)
    scope = user_scope_fixture()

    assert :ok =
             Lifecycle.run_hooks(:before_invite_member, [
               scope,
               unique_user_email(),
               [role_ids: []]
             ])

    assert trace() == [:first, :last]
  end

  test "registration validation names both origins and permits distinct callbacks", %{
    scope: scope
  } do
    legacy()

    h = %Handler{
      kind: :check,
      key: "accounts.member.invite",
      version: 1,
      id: "bridge",
      callback: RecordingCallback,
      legacy: [{First, :before_invite_member}]
    }

    Process.put(:handlers, [%{h | id: "original", legacy: []}])
    Invitation.install!(providers: [Domain])
    RecordingCallback.script("original", {:error, :original_veto})
    Process.put(:handlers, [h])

    assert_raise ArgumentError, ~r/Domain.*bridge.*slot 0.*First.before_invite_member/, fn ->
      Invitation.install!(providers: [Domain])
    end

    Process.put(:handlers, [%{h | id: "lifecycle.before_invite_member.slot_0", legacy: []}])

    assert_raise ArgumentError, ~r/overlaps lifecycle slot 0/, fn ->
      Invitation.install!(providers: [Domain])
    end

    assert {:error, :original_veto} =
             Accounts.invite_user_to_account(scope, unique_user_email(), [])

    Process.put(:handlers, [%{h | legacy: [{First, :before_delete_member}]}])
    Invitation.install!(providers: [Domain])
    TestEnv.put_env_on_exit(:goodbase, Accounts, lifecycle_hooks: [First])
    assert_raise ArgumentError, ~r/duplicate/, &Lifecycle.validate!/0
    TestEnv.put_env_on_exit(:goodbase, Accounts, lifecycle_hooks: [String])
    assert_raise ArgumentError, ~r/must implement/, &Lifecycle.validate!/0
  end

  test "veto and outer rollback discard deferred events", %{scope: scope} do
    TestEnv.put_env_on_exit(:goodbase, Accounts, lifecycle_hooks: [Hooks])
    email = unique_user_email()
    assert {:error, :seat_limit_reached} = Accounts.invite_user_to_account(scope, email, [])
    assert is_nil(Accounts.get_user_by_email(email))
    assert {:error, :failed} = Accounts.create_account(%{name: "Bad"})
    assert_received {:created, id, true}
    refute Repo.get(Account, id)

    assert {:error, :rollback} =
             Repo.transact(fn ->
               assert {:ok, _} = Accounts.register_user(%{email: email})
               {:error, :rollback}
             end)

    refute_received {:account_created, _, _}
    refute_received {:user_registered, _, _}
    refute_received {:member_invited, _, _}
  end

  test "cleanup runs in transaction, observers run after", %{scope: scope} do
    assert {:ok, member} = Accounts.invite_user_to_account(scope, unique_user_email(), [])
    assert_received {:user_registered, _, false}
    assert_received {:member_invited, _, false}
    assert {:ok, _} = Accounts.lock_account_member(scope, member.id)
    assert_received {:member_locked, _, false}
    assert {:ok, _} = Accounts.unlock_account_member(scope, member.id)
    assert_received {:member_unlocked, _, false}
    TestEnv.put_env_on_exit(:goodbase, :extra_lifecycle_hooks, disabled: false, test: Hooks)
    assert :ok = Accounts.delete_account_member(scope, member.id)
    assert_received {:removed, _, true}
    assert_received {:member_removed, _, false}
  end

  test "offboarding checks owner and impersonation", %{scope: scope, account: account, user: user} do
    assert {:error, :unauthorized} = Accounts.delete_account(user_scope_fixture(), account)
    assert {:error, :unauthorized} = Accounts.delete_user(%{scope | impersonator: %{}}, user)
    assert {:error, :last_owner} = Accounts.delete_user(scope, user)
    assert {:ok, _} = Accounts.delete_account(scope, account)
    assert_received {:account_deleted, _, false}
    assert {:ok, _} = Accounts.delete_user(scope, user)
    assert_received {:user_deleted, _, false}
  end

  test "transactional vetoes and exceptions undo offboarding and status changes", %{
    account: account,
    scope: scope
  } do
    other = user_scope_fixture()
    TestEnv.put_env_on_exit(:goodbase, Accounts, lifecycle_hooks: [Hooks])
    assert {:error, :blocked} = Accounts.set_account_status(account, :suspended)
    assert {:error, :blocked} = Accounts.delete_account(scope, account)
    assert Repo.reload!(account).status == :active
    assert Repo.reload!(scope.account_user)
    assert_raise RuntimeError, "cleanup failed", fn -> Accounts.delete_user(other, other.user) end
    assert Repo.reload!(other.user)
    refute_received {:account_deleted, _, _}
    refute_received {:account_status_changed, _, _}
    refute_received {:user_deleted, _, _}
  end

  test "administrators cannot use stale superadmin authority", %{account: account} do
    scope = Scope.for_user(superadmin_fixture())
    {:ok, _} = Accounts.set_superadmin(scope.user, false)
    assert {:error, :unauthorized} = Accounts.delete_account(scope, account)
    assert {:error, :unauthorized} = Accounts.delete_user(scope, user_fixture())
  end

  test "password and status changes", %{account: account, user: user} do
    set_password(user)
    assert_received {:user_password_updated, _, false}
    Accounts.set_account_status(account, :suspended)

    assert_received {:account_status_changed, %{previous_status: :active, status: :suspended},
                     false}
  end

  test "email and administrator changes emit only identifiers", %{user: user} do
    token =
      extract_user_token(fn url ->
        Accounts.deliver_user_update_email_instructions(
          %{user | email: unique_user_email()},
          user.email,
          url
        )
      end)

    assert {:ok, _} = Accounts.update_user_email(user, token)
    assert_received {:user_email_updated, updated, false}
    assert updated == %{user_id: user.id}
    scope = Scope.for_user(superadmin_fixture())
    assert_received {:user_confirmed, confirmed, false}
    assert confirmed == %{user_id: scope.user.id}

    assert {:ok, {key, _}} =
             Accounts.create_admin_key(scope, %{name: "Automation", scopes: ["api:read"]})

    assert_received {:admin_api_key_created, created, false}
    assert created == %{api_key_id: key.id, user_id: scope.user.id}
    assert {:ok, _} = Accounts.revoke_admin_key(scope, key)
    assert_received {:admin_api_key_revoked, ^created, false}
  end

  test "unlock veto keeps member locked while locking and no-op unlocks still succeed", %{
    scope: scope
  } do
    assert {:ok, member} = Accounts.invite_user_to_account(scope, unique_user_email(), [])
    TestEnv.put_env_on_exit(:goodbase, Accounts, lifecycle_hooks: [Hooks])

    assert {:ok, unchanged} = Accounts.unlock_account_member(scope, member.id)
    assert is_nil(unchanged.locked_at)
    refute_received {:member_unlocked, _, _}

    assert {:ok, locked} = Accounts.lock_account_member(scope, member.id)
    assert not is_nil(locked.locked_at)
    assert_received {:member_locked, _, false}

    assert {:error, :seat_limit_reached} = Accounts.unlock_account_member(scope, member.id)
    assert not is_nil(Repo.reload!(member).locked_at)
    refute_received {:member_unlocked, _, _}
  end
end
