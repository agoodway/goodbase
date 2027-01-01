defmodule GoodBase.HookAdoption.ChangeEventsTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  alias GoodBase.{Accounts, Hooks, Templates, TestEnv}
  alias GoodBase.HooksFixtures.RecordingDelivery

  @behaviour Hooks.Provider
  @behaviour Hooks.Observer

  @impl true
  def handlers do
    for key <-
          ~w(accounts.member.locked accounts.member.unlocked accounts.member.removed templates.saved templates.reset) do
      %Hooks.Handler{
        key: key,
        id: "test.change",
        kind: :emit,
        version: 1,
        mode: :durable,
        callback: __MODULE__
      }
    end
  end

  @impl true
  def handle(_, _), do: :ok

  def key, do: "tenant"
  def name, do: "Tenant"

  def templates do
    [
      %Templates.Template{
        key: "tenant:notice",
        label: "Notice",
        description: "Tenant notice",
        kind: "sms",
        defaults: %{body: "Default"},
        account_scoped: true
      }
    ]
  end

  setup do
    previous = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, previous) end)
    TestEnv.put_env_on_exit(:goodbase, :extra_template_sources, tenant: __MODULE__)

    TestEnv.put_env_on_exit(:goodbase, Hooks,
      providers: [__MODULE__],
      delivery: {RecordingDelivery, self()}
    )

    Hooks.validate!()
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    %{scope: account_scope_fixture(user, account), account: account}
  end

  test "only changed memberships emit once after commit", %{scope: scope, account: account} do
    member = account_user_fixture(user_fixture(), account)
    expected = %{"user_id" => member.user_id, "account_user_id" => member.id}
    account_id = account.id
    assert {:ok, _} = Accounts.lock_account_member(scope, member.id)
    assert {:ok, _} = Accounts.lock_account_member(scope, member.id)
    assert {:ok, _} = Accounts.unlock_account_member(scope, member.id)
    assert :ok = Accounts.delete_account_member(scope, member.id)

    for key <- ~w(accounts.member.locked accounts.member.unlocked accounts.member.removed) do
      assert_received {:committed, %{key: ^key, account_id: ^account_id, data: ^expected}, [_]}
    end

    refute_received {:committed, _, _}
  end

  test "staging failures roll back the lock and member deletion", %{
    scope: scope,
    account: account
  } do
    member = account_user_fixture(user_fixture(), account)
    Process.put(:staging_failure, true)

    assert {:error, %Hooks.Error{code: :staging_failed}} =
             Accounts.lock_account_member(scope, member.id)

    refute Repo.reload!(member).locked_at
    event = [:goodbase, :operation, :stop]
    ref = :telemetry_test.attach_event_handlers(self(), [event])
    on_exit(fn -> :telemetry.detach(ref) end)

    assert {:error, %Hooks.Error{code: :staging_failed}} =
             Accounts.delete_account_member(scope, member.id)

    assert_received {^event, ^ref, _, %{name: "members.remove", outcome: :failed, revision: 1}}
    refute_received {^event, ^ref, _, _}
    assert Repo.reload!(member)
    refute_received {:committed, _, _}
  end

  test "only account override changes emit the template key", %{scope: scope, account: account} do
    id = account.id
    opts = [account_id: id]
    key = "tenant:notice"
    assert {:ok, _} = Templates.save(key, %{body: "Global"}, superadmin_fixture())
    refute_received {:committed, _, _}
    assert {:ok, _} = Templates.save(key, %{body: "Private"}, scope, opts)
    assert_received {:committed, %{key: "templates.saved", account_id: ^id, data: data}, [_]}
    assert data == %{"key" => key}

    Process.put(:staging_failure, true)
    assert {:error, %Hooks.Error{code: :staging_failed}} = Templates.reset(key, scope, opts)
    assert Templates.render(key, %{}, opts).body == "Private"
    Process.delete(:staging_failure)
    assert :ok = Templates.reset(key, scope, opts)
    assert :ok = Templates.reset(key, scope, opts)
    assert_received {:committed, %{key: "templates.reset", account_id: ^id, data: ^data}, [_]}
    refute_received {:committed, _, _}
  end
end
