defmodule GoodBaseWeb.NotificationsLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBase.NotificationsFixtures

  alias GoodBase.Notifications
  alias GoodBase.Notifications.DeliverJob

  setup :register_and_log_in_user

  setup %{user: user} do
    account = account_fixture()
    account_user_fixture(user, account, :member)
    %{account: account, path: ~p"/dashboard/accounts/#{account.slug}/notifications"}
  end

  defp ago(s), do: DateTime.add(DateTime.utc_now(), -s, :second)

  test "lists notifications newest first; the unread filter hides read ones", ctx do
    old =
      notification_fixture(ctx.user, ctx.account, %{inserted_at: ago(300), params: %{"n" => 1}})

    read =
      notification_fixture(ctx.user, ctx.account, %{
        inserted_at: ago(200),
        read_at: DateTime.utc_now()
      })

    new =
      notification_fixture(ctx.user, ctx.account, %{inserted_at: ago(100), params: %{"n" => 3}})

    {:ok, view, _html} = live(ctx.conn, ctx.path)

    ids =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#notifications > li")
      |> LazyHTML.attribute("id")

    assert ids == ["notification-#{new.id}", "notification-#{read.id}", "notification-#{old.id}"]

    {:ok, view, _html} = live(ctx.conn, ctx.path <> "?status=eq.unread")
    assert has_element?(view, "#notification-#{new.id}")
    refute has_element?(view, "#notification-#{read.id}")
  end

  test "the kind filter narrows the list; a bogus kind is ignored", ctx do
    ping = notification_fixture(ctx.user, ctx.account)
    added = notification_fixture(ctx.user, ctx.account, %{kind: "members:added"})

    {:ok, view, _html} = live(ctx.conn, ctx.path <> "?kind=eq.members:added")
    assert has_element?(view, "#notification-#{added.id}")
    refute has_element?(view, "#notification-#{ping.id}")

    {:ok, view, _html} = live(ctx.conn, ctx.path <> "?kind=eq.nope:nope")
    assert has_element?(view, "#notification-#{ping.id}")
    assert has_element?(view, "#notification-#{added.id}")
  end

  test "load more appends the next page", ctx do
    oldest = notification_fixture(ctx.user, ctx.account, %{inserted_at: ago(10_000)})
    for i <- 1..50, do: notification_fixture(ctx.user, ctx.account, %{inserted_at: ago(i)})

    {:ok, view, _html} = live(ctx.conn, ctx.path)
    refute has_element?(view, "#notification-#{oldest.id}")

    view |> element("#load-more") |> render_click()
    assert has_element?(view, "#notification-#{oldest.id}")
    refute has_element?(view, "#load-more")
  end

  test "a new notification arrives live at the top", ctx do
    {:ok, view, _html} = live(ctx.conn, ctx.path)
    assert has_element?(view, "#notifications-empty")

    n = notification_fixture(ctx.user, ctx.account)
    DeliverJob.run(%{"ids" => [n.id]})
    _ = render(view)

    assert has_element?(view, "#notification-#{n.id}")
    refute has_element?(view, "#notifications-empty")
  end

  test "opening a notification marks it read and follows its path", ctx do
    n = notification_fixture(ctx.user, ctx.account)

    assert {:error, {:redirect, %{to: to}}} = live(ctx.conn, ctx.path <> "/#{n.id}/open")
    assert to == ~p"/dashboard/accounts/#{ctx.account.slug}"
    scope = account_scope_fixture(ctx.user, ctx.account)

    assert {:ok, %{notification: %{read_at: %DateTime{}}}} =
             Notifications.fetch_notification(scope, n.id)
  end

  test "opening another user's notification lands on the inbox and marks nothing", ctx do
    other = user_fixture()
    account_user_fixture(other, ctx.account)
    theirs = notification_fixture(other, ctx.account)

    assert {:error, {:live_redirect, %{to: to}}} =
             live(ctx.conn, ctx.path <> "/#{theirs.id}/open")

    assert to == ctx.path
    other_scope = account_scope_fixture(other, ctx.account)

    assert {:ok, %{notification: %{read_at: nil}}} =
             Notifications.fetch_notification(other_scope, theirs.id)
  end

  test "mark all read empties the unread view", ctx do
    n = notification_fixture(ctx.user, ctx.account)
    {:ok, view, _html} = live(ctx.conn, ctx.path <> "?status=eq.unread")

    view |> element("#notifications-mark-all") |> render_click()
    _ = render(view)
    refute has_element?(view, "#notification-#{n.id}")
    scope = account_scope_fixture(ctx.user, ctx.account)
    assert Notifications.unread_count(scope) == 0
  end
end
