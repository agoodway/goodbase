defmodule GoodBase.Spending.AlertSinkTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  alias GoodBase.{Notifications, Spending, TestEnv}

  alias GoodBase.AccountProfiles.Alerts.Job
  alias GoodBase.AccountProfiles.Override
  alias GoodBase.Accounts.AccountUser
  alias GoodBase.Authorization.RolePermission
  alias GoodBase.Notifications.{DeliverJob, Notification}
  alias GoodBase.Spending.{AlertJob, Ledger}
  def deliver(_), do: Process.get(:result, :ok)

  setup do
    account = account_fixture()
    owner = user_fixture()
    account_user_fixture(owner, account, :owner)
    account_user_fixture(user_fixture(), account, :admin)

    Repo.insert!(%Override{
      account_id: account.id,
      key: "alerts",
      value: %{"value" => %{"spending_thresholds" => true}}
    })

    key = "month/2026-12-01/financial/#{account.id}/total/money/80"
    Ledger.alert(key)
    TestEnv.put_env_on_exit(:goodbase, Spending, enabled: true)
    %{key: key, owner: owner, account: account}
  end

  test "account threshold job works without operator sink and excludes ordinary admins", c do
    assert %{result: :drained, counts: %{processed: 1}} = AlertJob.run(alerts: 3)
    assert [notice] = Repo.all(Notification)
    assert notice.user_id == c.owner.id
    assert notice.params["threshold"] == 80
  end

  test "revocation excludes the recipient at delivery time", c do
    Repo.delete_all(from a in AccountUser, where: a.user_id == ^c.owner.id)
    assert {:ok, :delivered} = Spending.deliver_alert()
    assert [] == Repo.all(Notification)
  end

  test "queued spending email and inbox access follow current permissions", %{account: account} do
    user = user_fixture()
    membership = account_user_fixture(user, account, nil)
    role = role_fixture(account, permissions: ["spending:view"])
    :ok = assign_role(membership, role)
    scope = account_scope_fixture(user, account)

    assert {:ok, _} =
             Notifications.update_preferences(scope, [
               %{kind: "account_profiles:spending", channel: :email, delivery: :immediate}
             ])

    assert {:ok, :delivered} = Spending.deliver_alert()
    notice = Repo.get_by!(Notification, user_id: user.id)
    assert notice.email == :immediate
    assert {:ok, [_]} = Notifications.list_notifications(scope)
    assert {:ok, _} = Notifications.fetch_notification(scope, notice.id)
    assert Notifications.unread_count(scope) == 1
    Repo.delete_all(from rp in RolePermission, where: rp.role_id == ^role.id)
    Notifications.subscribe(scope)
    assert %{"skipped" => 1} = DeliverJob.run(%{"ids" => [notice.id]})
    refute_received {:notification, _}
    assert Repo.reload!(notice).email_skip_reason == :ineligible
    assert {:ok, []} = Notifications.list_notifications(scope)
    assert :error = Notifications.fetch_notification(scope, notice.id)
    assert Notifications.unread_count(scope) == 0
    assert {:ok, 1} = Notifications.notify(account.id, "account_profiles:usage", [user.id])

    assert {:ok, [%{notification: %{kind: "account_profiles:usage"}}]} =
             Notifications.list_notifications(scope)
  end

  test "expired financial settings stay private after losing access", %{account: account} do
    user = user_fixture()
    membership = account_user_fixture(user, account, nil)
    role = role_fixture(account, permissions: ["spending:view"])
    :ok = assign_role(membership, role)
    scope = account_scope_fixture(user, account)
    policy = Repo.get_by!(Override, account_id: account.id, key: "alerts")

    Repo.update!(
      Ecto.Changeset.change(policy,
        value: %{"value" => %{"expiration" => true, "recipients" => ["members"]}}
      )
    )

    expiry = DateTime.add(Ledger.now(), 60)

    Repo.insert!(%Override{
      account_id: account.id,
      key: "spending.monthly.total",
      value: %{"value" => 99},
      expires_at: expiry
    })

    Job.run(expiry)
    assert {:ok, [%{notification: notice}]} = Notifications.list_notifications(scope)
    assert notice.params["event"] == "expired"
    Repo.delete_all(from rp in RolePermission, where: rp.role_id == ^role.id)
    assert :error = Notifications.fetch_notification(scope, notice.id)
  end

  test "partial operator failure, retention and retry never duplicate member delivery" do
    TestEnv.merge_keyword_env(:goodbase, Spending, alert_sink: __MODULE__)
    Process.put(:result, {:error, :offline})
    assert {:error, :offline} = Spending.deliver_alert()
    assert {1, _} = Repo.delete_all(Notification)
    Repo.query!("UPDATE spending_alerts SET due_at=clock_timestamp()")
    Process.put(:result, :ok)
    assert {:ok, :delivered} = Spending.deliver_alert()
    assert [] == Repo.all(Notification)
  end
end
