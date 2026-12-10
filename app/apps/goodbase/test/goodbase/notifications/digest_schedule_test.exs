defmodule GoodBase.Notifications.DigestScheduleTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Notifications
  alias GoodBase.Notifications.DigestSchedule

  setup do
    %{user: user, account: account} = member_with_template_role("member")
    %{scope: account_scope_fixture(user, account), user: user, account: account}
  end

  defp stored(account, user),
    do: Repo.get_by(DigestSchedule, account_id: account.id, user_id: user.id)

  defp local(%DateTime{} = at, zone), do: DateTime.shift_zone!(at, zone)

  defp assert_future(at), do: assert(DateTime.compare(at, DateTime.utc_now()) == :gt)

  test "reading with no schedule returns the default and writes nothing", ctx do
    schedule = Notifications.digest_schedule(ctx.scope)

    assert %{
             cadence: :weekdays,
             weekday: 1,
             send_time: ~T[07:00:00],
             time_zone: "Etc/UTC",
             enabled: true,
             active: false
           } = schedule

    assert_future(schedule.next_send_at)
    assert local(schedule.next_send_at, "Etc/UTC").hour == 7
    assert stored(ctx.account, ctx.user) == nil
  end

  test "a save persists the schedule and recomputes the next send", ctx do
    assert {:ok, schedule} =
             Notifications.update_digest_schedule(ctx.scope, %{
               "cadence" => "weekly",
               "weekday" => 5,
               "send_time" => "16:00",
               "time_zone" => "America/Chicago"
             })

    assert %{cadence: :weekly, weekday: 5, send_time: ~T[16:00:00], active: true} = schedule
    assert_future(schedule.next_send_at)
    next = local(schedule.next_send_at, "America/Chicago")
    assert {Date.day_of_week(next), next.hour, next.minute} == {5, 16, 0}

    assert %DigestSchedule{cadence: :weekly, next_send_at: next_send_at} =
             stored(ctx.account, ctx.user)

    assert next_send_at == schedule.next_send_at
  end

  test "changing only the time zone keeps the other fields", ctx do
    assert {:ok, schedule} =
             Notifications.update_digest_schedule(ctx.scope, %{
               "time_zone" => "America/New_York"
             })

    assert %{cadence: :weekdays, send_time: ~T[07:00:00], time_zone: "America/New_York"} =
             schedule

    next = local(schedule.next_send_at, "America/New_York")
    assert {next.hour, next.minute} == {7, 0}
    assert Date.day_of_week(next) in 1..5
  end

  for {attrs, field, message} <- [
        {%{"time_zone" => "Mars/Olympus"}, :time_zone, "is not a known time zone"},
        {%{"send_time" => "07:10"}, :send_time,
         "must be on a quarter hour (HH:00, HH:15, HH:30 or HH:45)"},
        {%{"send_time" => "7am"}, :send_time, "is invalid"},
        {%{"cadence" => "hourly"}, :cadence, "is invalid"},
        {%{"weekday" => 8}, :weekday, "must be less than or equal to 7"}
      ] do
    test "rejects #{inspect(attrs)} on #{field} and keeps the stored schedule", ctx do
      {:ok, _} = Notifications.update_digest_schedule(ctx.scope, %{"send_time" => "08:30"})
      before = stored(ctx.account, ctx.user)

      assert {:error, changeset} =
               Notifications.update_digest_schedule(ctx.scope, unquote(Macro.escape(attrs)))

      assert unquote(message) in errors_on(changeset)[unquote(field)]
      assert stored(ctx.account, ctx.user) == before
    end
  end

  test "an error message does not echo the submitted value", ctx do
    {:error, changeset} =
      Notifications.update_digest_schedule(ctx.scope, %{"time_zone" => "Secret/Zone"})

    refute inspect(errors_on(changeset)) =~ "Secret"
  end

  test "turning digests off and on gives a future next send", ctx do
    assert {:ok, %{enabled: false}} =
             Notifications.update_digest_schedule(ctx.scope, %{"enabled" => false})

    assert {:ok, %{enabled: true} = schedule} =
             Notifications.update_digest_schedule(ctx.scope, %{"enabled" => "true"})

    assert_future(schedule.next_send_at)
  end

  test "change_digest_schedule/2 validates without writing", ctx do
    changeset = Notifications.change_digest_schedule(ctx.scope, %{"send_time" => "07:10"})

    refute changeset.valid?
    assert stored(ctx.account, ctx.user) == nil
  end

  test "a former member is unauthorized", ctx do
    Repo.delete_all(
      from(au in GoodBase.Accounts.AccountUser,
        where: au.user_id == ^ctx.user.id and au.account_id == ^ctx.account.id
      )
    )

    assert {:error, :unauthorized} =
             Notifications.update_digest_schedule(ctx.scope, %{"enabled" => false})

    assert stored(ctx.account, ctx.user) == nil
  end

  describe "activation by notify/4" do
    defp route_ping_to_digest(scope) do
      {:ok, _} =
        Notifications.update_preferences(scope, [
          %{kind: "fixture:ping", channel: :email, delivery: :digest}
        ])
    end

    test "a digest-routed notification creates the default schedule once", ctx do
      route_ping_to_digest(ctx.scope)

      {:ok, 1} = Notifications.notify(ctx.account.id, "fixture:ping", [ctx.user.id])

      assert %DigestSchedule{
               cadence: :weekdays,
               weekday: 1,
               send_time: ~T[07:00:00],
               time_zone: "Etc/UTC",
               enabled: true
             } = first = stored(ctx.account, ctx.user)

      assert_future(first.next_send_at)

      {:ok, 1} = Notifications.notify(ctx.account.id, "fixture:ping", [ctx.user.id])
      assert stored(ctx.account, ctx.user) == first
    end

    test "a disabled schedule stays disabled", ctx do
      route_ping_to_digest(ctx.scope)
      {:ok, _} = Notifications.update_digest_schedule(ctx.scope, %{"enabled" => false})

      {:ok, 1} = Notifications.notify(ctx.account.id, "fixture:ping", [ctx.user.id])

      assert %DigestSchedule{enabled: false} = stored(ctx.account, ctx.user)
    end

    test "an immediate notification creates no schedule", ctx do
      {:ok, 1} = Notifications.notify(ctx.account.id, "fixture:ping", [ctx.user.id])

      assert stored(ctx.account, ctx.user) == nil
    end

    test "only digest recipients get a schedule", ctx do
      other = user_fixture()
      account_user_fixture(other, ctx.account, :member)
      route_ping_to_digest(ctx.scope)

      {:ok, 2} = Notifications.notify(ctx.account.id, "fixture:ping", [ctx.user.id, other.id])

      assert stored(ctx.account, ctx.user)
      assert stored(ctx.account, other) == nil
    end

    test "a notify rolled back by its caller leaves no schedule", ctx do
      route_ping_to_digest(ctx.scope)

      {:error, :undo} =
        Repo.transaction(fn ->
          {:ok, 1} = Notifications.notify(ctx.account.id, "fixture:ping", [ctx.user.id])
          Repo.rollback(:undo)
        end)

      assert stored(ctx.account, ctx.user) == nil
    end

    test "default and auto-activated schedules inherit user then account time zone" do
      account = account_fixture(%{time_zone: "America/Chicago"})
      user_a = user_fixture()
      user_b = user_fixture()
      account_user_fixture(user_a, account, :member)
      account_user_fixture(user_b, account, :member)

      {:ok, user_b} =
        GoodBase.Accounts.update_user_preferences(user_scope_fixture(user_b), %{
          "time_zone" => "Asia/Tokyo"
        })

      scope_a = account_scope_fixture(user_a, account)
      scope_b = account_scope_fixture(user_b, account)

      assert Notifications.digest_schedule(scope_a).time_zone == "America/Chicago"
      assert Notifications.digest_schedule(scope_b).time_zone == "Asia/Tokyo"

      route_ping_to_digest(scope_a)
      route_ping_to_digest(scope_b)

      {:ok, 2} = Notifications.notify(account.id, "fixture:ping", [user_a.id, user_b.id])

      assert stored(account, user_a).time_zone == "America/Chicago"
      assert stored(account, user_b).time_zone == "Asia/Tokyo"
    end
  end
end
