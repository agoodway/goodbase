defmodule GoodBase.Notifications.SweepTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AuthorizationFixtures
  import GoodBase.NotificationsFixtures

  alias GoodBase.Notifications.Sweep

  setup do
    member_with_template_role("member")
  end

  defp minutes_ago(m), do: DateTime.add(DateTime.utc_now(), -m * 60, :second)

  defp deliver_inputs do
    Repo.all(
      from r in "runs",
        prefix: "pgflow",
        where: r.flow_slug == "notification_deliver",
        select: r.input
    )
  end

  test "re-enqueues a lost email, skips a recent one, fails an exhausted one", ctx do
    lost =
      notification_fixture(ctx.user, ctx.account, %{
        email: :immediate,
        inserted_at: minutes_ago(11)
      })

    _recent =
      notification_fixture(ctx.user, ctx.account, %{
        email: :immediate,
        inserted_at: minutes_ago(5)
      })

    exhausted =
      notification_fixture(ctx.user, ctx.account, %{
        email: :immediate,
        email_attempts: 5,
        inserted_at: minutes_ago(11)
      })

    _leased =
      notification_fixture(ctx.user, ctx.account, %{
        email: :immediate,
        inserted_at: minutes_ago(11),
        email_lease_until: DateTime.add(DateTime.utc_now(), 60, :second)
      })

    assert %{"requeued" => 1, "failed" => 1} = Sweep.run()
    assert %{"ids" => [lost.id], "broadcast" => false} in deliver_inputs()
    assert Repo.reload(exhausted).email_failed_at
  end
end
