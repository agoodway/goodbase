defmodule GoodBase.Notifications.SweepTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AuthorizationFixtures
  import GoodBase.NotificationsFixtures

  alias GoodBase.Notifications.{PushDevice, Sweep}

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

  test "prunes at most 500 expired registrations even with push disabled", ctx do
    now = DateTime.utc_now()

    devices =
      for i <- 1..502 do
        %{
          installation_id: Ecto.UUID.generate(),
          user_id: ctx.user.id,
          topic: "test.app",
          environment: :sandbox,
          token: Base.encode16(<<i::256>>),
          updated_at: if(i == 502, do: now, else: DateTime.add(now, -7, :day))
        }
      end

    Repo.insert_all(PushDevice, devices)
    assert %{"expired_devices" => 500} = Sweep.run()
    assert Repo.aggregate(PushDevice, :count) == 2
    assert %{"expired_devices" => 1} = Sweep.run()
    assert Repo.one!(PushDevice).installation_id == List.last(devices).installation_id
  end

  test "splits a backlog into bounded delivery jobs without rebroadcasting", ctx do
    ids =
      for _ <- 1..26 do
        notification_fixture(ctx.user, ctx.account, %{
          email: :immediate,
          inserted_at: minutes_ago(11)
        }).id
      end

    assert %{"requeued" => 26} = Sweep.run()
    batches = for %{"ids" => batch, "broadcast" => false} <- deliver_inputs(), do: batch
    assert Enum.all?(batches, &(length(&1) <= 25))
    assert Enum.sort(List.flatten(batches)) == Enum.sort(ids)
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
