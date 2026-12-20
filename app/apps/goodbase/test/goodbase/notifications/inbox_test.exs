defmodule GoodBase.Notifications.InboxTest do
  use GoodBase.DataCase, async: true

  import ExUnit.CaptureLog
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBase.NotificationsFixtures

  alias GoodBase.Notifications

  setup do
    %{user: user, account: account} = member_with_template_role("member")
    %{user: user, account: account, scope: account_scope_fixture(user, account)}
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)
  defp ids({:ok, items}), do: Enum.map(items, & &1.notification.id)

  test "lists newest first and pages with after; equal times order by id", ctx do
    at = ago(60)
    old = notification_fixture(ctx.user, ctx.account, %{inserted_at: ago(120)})
    tie = for _ <- 1..2, do: notification_fixture(ctx.user, ctx.account, %{inserted_at: at})
    new = notification_fixture(ctx.user, ctx.account, %{inserted_at: ago(1)})
    [tie_high, tie_low] = tie |> Enum.map(& &1.id) |> Enum.sort(:desc)

    assert ids(Notifications.list_notifications(ctx.scope)) ==
             [new.id, tie_high, tie_low, old.id]

    assert ids(Notifications.list_notifications(ctx.scope, limit: 2)) == [new.id, tie_high]

    assert ids(Notifications.list_notifications(ctx.scope, after: tie_high, limit: 2)) ==
             [tie_low, old.id]
  end

  test "items carry their kind and rendered content", ctx do
    notification_fixture(ctx.user, ctx.account, %{params: %{"n" => 7}})

    assert {:ok, [%{kind: %{name: "fixture:ping"}, rendered: rendered}]} =
             Notifications.list_notifications(ctx.scope)

    assert rendered == %{
             title: "Ping 7",
             body: nil,
             path: "/dashboard/accounts/#{ctx.account.slug}"
           }
  end

  test "filters by unread and kind; rejects bad options", ctx do
    read = notification_fixture(ctx.user, ctx.account, %{read_at: DateTime.utc_now()})
    unread = notification_fixture(ctx.user, ctx.account)
    added = notification_fixture(ctx.user, ctx.account, %{kind: "members:added"})

    assert ids(Notifications.list_notifications(ctx.scope, unread: true)) |> Enum.sort() ==
             Enum.sort([unread.id, added.id])

    assert ids(Notifications.list_notifications(ctx.scope, kind: "fixture:ping")) |> Enum.sort() ==
             Enum.sort([read.id, unread.id])

    assert {:error, {:invalid, :kind}} = Notifications.list_notifications(ctx.scope, kind: "x:y")
    assert {:error, {:invalid, :limit}} = Notifications.list_notifications(ctx.scope, limit: 501)
    assert {:error, {:invalid, :limit}} = Notifications.list_notifications(ctx.scope, limit: 0)
    assert {:error, {:invalid, :after}} = Notifications.list_notifications(ctx.scope, after: "x")
  end

  test "another user's notification as cursor is not found", ctx do
    other = user_fixture()
    account_user_fixture(other, ctx.account)
    theirs = notification_fixture(other, ctx.account)

    assert {:error, :not_found} = Notifications.list_notifications(ctx.scope, after: theirs.id)
  end

  test "hides in_app off, expired and removed-kind rows from the list and the count", ctx do
    notification_fixture(ctx.user, ctx.account, %{in_app: :off, email: :immediate})
    notification_fixture(ctx.user, ctx.account, %{inserted_at: ago(91 * 86_400)})
    notification_fixture(ctx.user, ctx.account, %{kind: "gone:kind"})
    kept = notification_fixture(ctx.user, ctx.account, %{inserted_at: ago(89 * 86_400)})

    assert ids(Notifications.list_notifications(ctx.scope)) == [kept.id]
    assert Notifications.unread_count(ctx.scope) == 1
  end

  test "mark_read ignores another user's ids", ctx do
    other = user_fixture()
    account_user_fixture(other, ctx.account)
    theirs = notification_fixture(other, ctx.account)
    mine = notification_fixture(ctx.user, ctx.account)

    assert {:ok, 1} = Notifications.mark_read(ctx.scope, %{ids: [theirs.id, mine.id]})
    assert Repo.reload(theirs).read_at == nil
    assert Repo.reload(mine).read_at
    assert {:ok, 0} = Notifications.mark_read(ctx.scope, %{ids: [mine.id]})
  end

  test "mark_read all clears the count and tells subscribers", ctx do
    for _ <- 1..3, do: notification_fixture(ctx.user, ctx.account)
    :ok = Notifications.subscribe(ctx.scope)

    assert {:ok, 3} = Notifications.mark_read(ctx.scope, %{all: true})
    assert Notifications.unread_count(ctx.scope) == 0
    assert_receive {:notifications_marked, %{all: true}}
  end

  test "mark_read rejects a bad selection", ctx do
    assert {:error, {:invalid, :ids}} = Notifications.mark_read(ctx.scope, %{ids: []})
    assert {:error, {:invalid, :ids}} = Notifications.mark_read(ctx.scope, %{ids: ["x"]})
    assert {:error, {:invalid, :ids}} = Notifications.mark_read(ctx.scope, %{all: false})
  end

  test "a source that raises renders the kind label", ctx do
    notification_fixture(ctx.user, ctx.account, %{params: %{"raise" => true}})

    log =
      capture_log(fn ->
        assert {:ok, [%{rendered: %{title: "Ping", path: nil}}]} =
                 Notifications.list_notifications(ctx.scope)
      end)

    assert log =~ "kind=fixture:ping"
  end
end
