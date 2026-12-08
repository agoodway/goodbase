defmodule GoodBase.Notifications.RetentionTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AuthorizationFixtures
  import GoodBase.NotificationsFixtures

  alias GoodBase.Notifications.{Notification, Preference, Retention}

  setup do
    member_with_template_role("member")
  end

  defp days_ago(d), do: DateTime.add(DateTime.utc_now(), -d * 86_400, :second)

  test "deletes expired rows and rows and preferences of removed kinds", ctx do
    expired = notification_fixture(ctx.user, ctx.account, %{inserted_at: days_ago(91)})
    kept = notification_fixture(ctx.user, ctx.account, %{inserted_at: days_ago(89)})
    gone = notification_fixture(ctx.user, ctx.account, %{kind: "gone:kind"})
    now = DateTime.utc_now()

    Repo.insert_all(Preference, [
      %{
        account_id: ctx.account.id,
        user_id: ctx.user.id,
        kind: "gone:kind",
        channel: :email,
        delivery: :off,
        inserted_at: now,
        updated_at: now
      },
      %{
        account_id: ctx.account.id,
        user_id: ctx.user.id,
        kind: "fixture:ping",
        channel: :email,
        delivery: :off,
        inserted_at: now,
        updated_at: now
      }
    ])

    assert %{"deleted" => 2} = Retention.run()

    ids = Repo.all(from n in Notification, where: n.user_id == ^ctx.user.id, select: n.id)
    assert ids == [kept.id]
    refute expired.id in ids or gone.id in ids

    assert Repo.all(from p in Preference, where: p.user_id == ^ctx.user.id, select: p.kind) ==
             ["fixture:ping"]
  end
end
