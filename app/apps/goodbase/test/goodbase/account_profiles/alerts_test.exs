defmodule GoodBase.AccountProfiles.AlertsTest do
  use GoodBase.DataCase, async: false
  alias GoodBase.{AccountProfiles, AccountProfilesFixtures, Usage}
  alias GoodBase.AccountProfiles.{Alerts.Job, Command, Override, Reconciler, Store}
  alias GoodBase.Notifications.Notification

  setup do
    ctx = AccountProfilesFixtures.install!()

    policy = %{
      "recipients" => ["members"],
      "thresholds" => [50, 80],
      "reminders" => [3600, 60],
      "expiration" => true
    }

    put(ctx.account.id, "alerts", policy)
    Map.put(ctx, :now, AccountProfilesFixtures.at())
  end

  defp put(id, key, value, opts \\ []) do
    Repo.insert!(struct!(%Override{account_id: id, key: key, value: %{"value" => value}}, opts))
  end

  test "an orphan reaches operators once and recovery before delivery suppresses the alert",
       ctx do
    config = AccountProfilesFixtures.config()

    without_partner =
      Keyword.update!(config, :profiles, &Enum.reject(&1, fn p -> p.key == "partner" end))

    restore = Keyword.put(config, :reviewed, ["partner"])
    assert {:ok, _} = Reconciler.apply(1, without_partner)
    assert {:ok, _} = Reconciler.apply(2, restore)
    Job.run(ctx.now)
    assert Repo.all(Notification) == []

    assert {:ok, _} = Reconciler.apply(3, without_partner)
    Job.run(ctx.now)
    Job.run(ctx.now)

    assert [
             %{
               kind: "account_profiles:operations",
               account_id: nil,
               user_id: recipient,
               params: %{"event" => "orphan"}
             }
           ] = Repo.all(Notification)

    assert recipient == ctx.operator.user.id
  end

  test "operators receive a system notification without notifying members", ctx do
    policy = Repo.get_by!(Override, key: "alerts")

    Repo.update!(
      change(policy, value: %{"value" => %{"recipients" => ["operators"], "thresholds" => [50]}})
    )

    assert {:ok, _} = Usage.consume(ctx.account.id, "exports", 60_000, "half", ctx.now)
    Job.run(ctx.now)
    Job.run(ctx.now)

    assert [
             %{
               kind: "account_profiles:operations",
               account_id: nil,
               user_id: recipient,
               params: %{"event" => "threshold", "threshold" => 50}
             }
           ] = Repo.all(Notification)

    assert recipient == ctx.operator.user.id
  end

  test "a threshold jump is delivered once per crossed threshold per member",
       %{
         account: a,
         now: now
       } = ctx do
    assert {:ok, _} = Usage.consume(a.id, "exports", 90_000, "jump", now)
    Job.run(now)
    Job.run(now)

    for scope <- [ctx.member, ctx.admin] do
      assert [50, 80] ==
               Enum.sort(
                 for %{"event" => "threshold", "key" => "exports", "threshold" => t} <-
                       inbox(scope, "usage"),
                     do: t
               )
    end

    assert {:ok, _} = Usage.consume(a.id, "exports", 90_000, "next", DateTime.add(now, 31, :day))
    Job.run(DateTime.add(now, 63, :day))

    for scope <- [ctx.member, ctx.admin] do
      assert [50, 80] ==
               Enum.sort(
                 for %{"event" => "threshold", "key" => "exports", "threshold" => t} <-
                       inbox(scope, "usage"),
                     do: t
               )
    end
  end

  test "changed, cancelled and internal exceptions never replay obsolete reminders", %{
    account: a,
    now: now
  } do
    expiry = DateTime.add(now, 60)
    put(a.id, "exports", 120_000, internal: true, reason: "private", expires_at: expiry)
    visible = put(a.id, "retention", 5, expires_at: expiry, reason: "sensitive")
    Job.run(now)
    assert Repo.aggregate(Notification, :count) == 2
    Repo.delete!(visible)
    Job.run(expiry)
    assert Repo.aggregate(Notification, :count) == 2
    refute inspect(Repo.all(Notification)) =~ ~r/private|sensitive|exports/
  end

  test "preferences are checked after the event and before delivery", ctx do
    assert {:ok, _} = Usage.consume(ctx.account.id, "exports", 60_000, "half", ctx.now)

    assert {:ok, _} =
             GoodBase.Notifications.update_preferences(ctx.member, [
               %{kind: "account_profiles:usage", channel: :in_app, delivery: :off}
             ])

    Job.run(ctx.now)
    assert inbox(ctx.member, "usage") == []
    assert [%{"threshold" => 50}] = inbox(ctx.admin, "usage")
  end

  test "a new revision schedules a fresh reminder without replaying the old expiry", ctx do
    row = put(ctx.account.id, "retention", 5, expires_at: DateTime.add(ctx.now, 60))
    Job.run(ctx.now)
    Repo.update!(Ecto.Changeset.change(row, revision: 2, expires_at: DateTime.add(ctx.now, 600)))
    Job.run(DateTime.add(ctx.now, 61))
    assert Enum.frequencies_by(Repo.all(Notification), & &1.params["event"]) == %{"reminder" => 4}
  end

  test "late workers deliver only expiry", %{account: a, now: now} = ctx do
    put(a.id, "retention", 5, expires_at: DateTime.add(now, 20))
    Job.run(DateTime.add(now, 30))
    Job.run(DateTime.add(now, 40))

    for scope <- [ctx.member, ctx.admin],
        do: assert([%{"event" => "expired", "key" => "retention"}] = inbox(scope, "changes"))
  end

  test "only the latest assignment is announced when an account moves back", ctx do
    put(ctx.account.id, "api", "allow")
    policy = Repo.get_by!(Override, key: "alerts")

    Repo.update!(
      Ecto.Changeset.change(policy,
        value: %{"value" => %{"assignment" => true, "recipients" => ["members"]}}
      )
    )

    for action <- ["assign", "clear_assignment", "assign"] do
      cmd = %Command{
        action: action,
        account_id: ctx.account.id,
        profile_id: if(action == "assign", do: ctx.custom.id)
      }

      assert {:ok, preview} = AccountProfiles.preview(ctx.operator, cmd)
      assert {:ok, _} = AccountProfiles.apply_change(ctx.operator, cmd, preview.token)
    end

    Job.run(ctx.now)

    for scope <- [ctx.member, ctx.admin],
        do: assert([%{"event" => "assignment"}] = inbox(scope, "changes"))
  end

  defp inbox(scope, kind) do
    {:ok, items} =
      GoodBase.Notifications.list_notifications(scope, kind: "account_profiles:" <> kind)

    Enum.map(items, & &1.notification.params)
  end

  test "delivery continues past the first batch", ctx do
    events = for _ <- 1..251, do: %{id: Ecto.UUID.bingenerate(), kind: "change", payload: %{}}
    Repo.insert_all("account_profile_events", events)
    assert %{processed: n} = Job.run(ctx.now)
    assert n >= 251
    assert %{processed: 0} = Job.run(ctx.now)
  end

  test "deleting an assigned profile notifies members of the replacement", ctx do
    put(ctx.account.id, "api", "allow")
    policy = Repo.get_by!(Override, key: "alerts")

    Repo.update!(
      change(policy, value: %{"value" => %{"assignment" => true, "recipients" => ["members"]}})
    )

    replacement = Store.profile(ctx.account.id)

    for cmd <- [
          %Command{action: "assign", account_id: ctx.account.id, profile_id: ctx.custom.id},
          %Command{action: "delete", profile_id: ctx.custom.id, replacement_id: replacement.id}
        ] do
      assert {:ok, p} = AccountProfiles.preview(ctx.operator, cmd)
      assert {:ok, _} = AccountProfiles.apply_change(ctx.operator, cmd, p.token)
    end

    Job.run(ctx.now)
    assert [%{"event" => "assignment"}] = inbox(ctx.member, "changes")
  end
end
