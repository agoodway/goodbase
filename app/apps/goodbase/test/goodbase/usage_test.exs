defmodule GoodBase.UsageTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  alias GoodBase.AccountProfiles.Alerts.Job
  alias GoodBase.AccountProfiles.{Assignment, Profile}
  alias GoodBase.Spending.Report
  alias GoodBase.{TestEnv, Usage}

  @at ~U[2028-02-29 23:59:59Z]
  @reset ~U[2028-03-01 00:00:00.000000Z]
  @key "usage.api"

  defmodule Fixture do
    alias GoodBase.AccountProfiles.Definition

    def definitions do
      resources =
        struct!(Definition,
          key: "seats",
          kind: :limit,
          default: 1,
          meter: :resource,
          provider: __MODULE__
        )

      jobs =
        struct!(Definition,
          key: "jobs",
          kind: :limit,
          default: 1,
          meter: :concurrent
        )

      [
        resources,
        jobs
        | for(
            mode <- [:hard, :soft, :monitor],
            do:
              struct!(Definition,
                key: to_string(mode),
                kind: :limit,
                default: 0,
                mode: mode,
                period: :day
              )
          )
      ]
    end

    defdelegate counts(ids), to: GoodBase.AccountProfilesFixtures

    def count(id),
      do:
        Repo.aggregate(
          from(m in GoodBase.Accounts.AccountUser, where: m.account_id == ^id),
          :count
        )
  end

  setup do
    TestEnv.put_env_on_exit(:goodbase, :extra_profile_sources, usage: Fixture)
    account = account_fixture()
    %{account: account, id: account.id}
  end

  test "retries bind to original UTC month and payload", %{id: id} do
    assert {:ok, receipt} = Usage.consume(id, @key, 3, "first", @at)
    assert {:ok, ^receipt} = Usage.consume(id, @key, 3, "first", @reset)
    assert {:error, :event_conflict} = Usage.consume(id, @key, 4, "first", @reset)
    assert {:error, :event_conflict} = Usage.reserve(id, @key, 3, "first", @reset)

    assert {:ok, %{current: 3, reset: @reset, remaining: "unlimited"}} =
             Usage.status(id, @key, @at)

    assert {:ok, %{current: 0}} = Usage.status(id, @key, @reset)
  end

  test "a lower profile cap preserves usage and blocks growth", %{id: id} do
    assert {:ok, _} = Usage.consume(id, @key, 4, "baseline", @at)
    profile = Repo.insert!(%Profile{key: "smaller", label: "Smaller", values: %{@key => 2}})
    Repo.insert!(%Assignment{account_id: id, profile_id: profile.id})
    assert {:error, :limit_exceeded} = Usage.consume(id, @key, 1, "extra", @at)
    assert {:ok, %{current: 4, remaining: 0, limit: 2}} = Usage.status(id, @key, @at)
  end

  test "reservation settlement returns unused units, rejects overcommit and settles once", %{
    id: id
  } do
    assert {:ok, r} = Usage.reserve(id, @key, 7, "hold", @at)
    assert {:error, :over_commit} = Usage.commit(r, 8, @at)
    assert {:ok, final} = Usage.commit(r, 4, @reset)
    assert {:ok, ^final} = Usage.commit(r, 4, @reset)
    assert {:error, :event_conflict} = Usage.commit(r, 3, @reset)
    assert {:ok, %{current: 4, reserved: 0}} = Usage.status(id, @key, @at)
    assert [%{current: 4}] = Usage.history(id, @key, 1, 10)
  end

  test "current non-consumption windows ignore the default monthly period", %{id: id} do
    operator = user_scope_fixture(superadmin_fixture())
    assert {:ok, 0} = Usage.recount(id, "seats")
    assert {:ok, _} = Usage.reserve(id, "jobs", 1, "reserved", @at)

    assert {:ok, %{items: items}} =
             Report.usage_windows(operator, {:account, id}, @at)

    assert [
             %{key: "jobs", reserved: 1, reset_at: nil},
             %{key: "seats", current: 0, reset_at: nil}
           ] = items
  end

  test "cancellation and expiry release concurrent capacity", %{id: id} do
    assert {:ok, r} = Usage.reserve(id, "jobs", 1, "a", @at)
    assert {:error, :limit_exceeded} = Usage.reserve(id, "jobs", 1, "b", @at)
    assert {:ok, cancelled} = Usage.cancel(r, @at)
    assert {:ok, ^cancelled} = Usage.cancel(r, @at)
    assert {:ok, b} = Usage.reserve(id, "jobs", 1, "b", @at)
    assert {:ok, %{reserved: 0}} = Usage.status(id, "jobs", b.expires_at)
    assert :ok = Usage.reconcile(b.expires_at)
    assert {:error, :expired} = Usage.commit(b, 1, b.expires_at)
    assert {:ok, _} = Usage.reserve(id, "jobs", 1, "c", b.expires_at)
  end

  test "zero denies only hard limits and monitor is silent", %{id: id} do
    account = Repo.get!(GoodBase.Accounts.Account, id)
    user = user_fixture()
    account_user_fixture(user, account)
    scope = GoodBase.AuthorizationFixtures.account_scope_fixture(user, account)

    for {key, value} <- [
          {"alerts", %{"blocked" => true, "thresholds" => [100], "recipients" => ["members"]}},
          {"monitor", 1}
        ] do
      Repo.insert!(%GoodBase.AccountProfiles.Override{
        account_id: id,
        key: key,
        value: %{"value" => value}
      })
    end

    assert {:error, :limit_exceeded} = Usage.consume(id, "hard", 1, "x", @at)
    assert {:ok, _} = Usage.consume(id, "soft", 1, "x", @at)
    assert {:ok, _} = Usage.consume(id, "monitor", 1, "x", @at)

    Job.run(@at)

    assert {:ok, [%{notification: %{params: %{"key" => "hard", "event" => "blocked"}}}]} =
             GoodBase.Notifications.list_notifications(scope, kind: "account_profiles:usage")

    assert {:ok, %{current: 1}} = Usage.status(id, "monitor", @at)
    assert {:ok, %{current: 1}} = Usage.status(id, "soft", @at)
  end

  test "live resources recount, reject growth atomically and permit release", %{
    account: a,
    id: id
  } do
    assert {:ok, 0} = Usage.recount(id, "seats")
    first = account_user_fixture(user_fixture(), a)
    assert {:ok, %{current: 1}} = Usage.status(id, "seats", @at)
    assert {:ok, 1} = Usage.recount(id, "seats")
    assert [%{current: 1}] = Usage.history(id, "seats", 1, 10)
    second = user_fixture()

    assert {:error, :limit_exceeded} =
             Usage.mutate(id, "seats", fn -> {:ok, account_user_fixture(second, a)} end)

    assert {:ok, %{current: 1}} = Usage.status(id, "seats", @at)
    assert {:ok, _} = Usage.mutate(id, "seats", fn -> Repo.delete(first) end)
    assert {:ok, %{current: 0}} = Usage.status(id, "seats", @at)
  end

  test "resource callback error rolls back intermediate writes", %{account: account, id: id} do
    user = user_fixture()
    assert {:ok, 0} = Usage.recount(id, "seats")

    assert {:error, :aborted} =
             Usage.mutate(id, "seats", fn ->
               account_user_fixture(user, account)
               {:error, :aborted}
             end)

    assert {:ok, %{current: 0}} = Usage.status(id, "seats", @at)
    assert [%{current: 0}] = Usage.history(id, "seats", 1, 10)
  end

  test "unlimited dispatches preserve reservations and count toward a later hard limit", %{id: id} do
    assert {:ok, 1} = Usage.dispatch(id, @key, @at)
    assert {:ok, hold} = Usage.reserve(id, @key, 3, "parallel", @at)
    assert {:ok, 2} = Usage.dispatch(id, @key, @at)
    assert {:ok, %{current: 2, reserved: 3}} = Usage.status(id, @key, @at)
    assert {:ok, _} = Usage.commit(hold, 1, @at)
    profile = Repo.insert!(%Profile{key: "capped", label: "Capped", values: %{@key => 3}})
    Repo.insert!(%Assignment{account_id: id, profile_id: profile.id})
    assert {:error, :limit_exceeded} = Usage.dispatch(id, @key, @at)
    assert {:ok, %{current: 3, reserved: 0}} = Usage.status(id, @key, @at)
  end

  test "dispatch increments share capacity with reservations without permanent receipts", %{
    id: id
  } do
    now = DateTime.add(@at, -3600)

    Repo.insert!(%GoodBase.AccountProfiles.Override{
      account_id: id,
      key: @key,
      value: %{"value" => 2}
    })

    assert {:ok, hold} = Usage.reserve(id, @key, 1, "hold", now)
    assert {:ok, 1} = Usage.dispatch(id, @key, now)
    assert {:error, :limit_exceeded} = Usage.dispatch(id, @key, now)
    assert {:ok, 2} = Usage.dispatch(id, @key, hold.expires_at)
    assert {:ok, 1} = Usage.dispatch(id, "usage.mcp", now)

    assert Repo.aggregate(from(r in GoodBase.Usage.Receipt, where: r.account_id == ^id), :count) ==
             1
  end
end
