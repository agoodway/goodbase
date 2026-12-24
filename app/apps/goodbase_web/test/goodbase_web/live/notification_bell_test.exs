defmodule GoodBaseWeb.NotificationBellTest do
  use GoodBaseWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import GoodBase.AccountsFixtures
  import GoodBase.NotificationsFixtures

  alias GoodBase.Notifications
  alias GoodBase.Notifications.{DeliverJob, Notification}
  alias GoodBase.Repo

  setup :register_and_log_in_user

  setup %{user: user} do
    account = account_fixture()
    account_user_fixture(user, account, :member)
    %{account: account}
  end

  defp dashboard(ctx), do: live(ctx.conn, ~p"/dashboard/accounts/#{ctx.account.slug}")

  test "the badge appears live when a notification arrives", ctx do
    {:ok, view, _html} = dashboard(ctx)
    refute has_element?(view, "#notification-bell-count")
    assert has_element?(view, "#notification-bell-panel-trigger[aria-label='Notifications']")

    {:ok, 1} = Notifications.notify(ctx.account.id, "fixture:ping", [ctx.user.id])
    [n] = Repo.all(Notification)
    DeliverJob.run(%{"ids" => [n.id]})
    render(view)

    assert has_element?(view, "#notification-bell-count", "1")

    assert has_element?(
             view,
             "#notification-bell-panel-trigger[aria-label='Notifications, 1 unread']"
           )
  end

  test "an open panel refreshes after delivery and reads in another session", ctx do
    {:ok, view, _} = dashboard(ctx)
    view |> with_target("#notification-bell") |> render_hook("load", %{})
    {:ok, 1} = Notifications.notify(ctx.account.id, "fixture:ping", [ctx.user.id])
    [notice] = Repo.all(Notification)
    DeliverJob.run(%{"ids" => [notice.id]})
    item = "#notification-bell-items #notification-bell-item-#{notice.id}"
    assert has_element?(view, item <> "[data-unread=true]")
    scope = GoodBase.AuthorizationFixtures.account_scope_fixture(ctx.user, ctx.account)
    assert {:ok, 1} = Notifications.mark_read(scope, %{ids: [notice.id]})
    assert has_element?(view, item)
    refute has_element?(view, item <> "[data-unread=true]")
  end

  test "opening the panel lists notifications; mark read clears the badge", ctx do
    n = notification_fixture(ctx.user, ctx.account, %{params: %{"n" => 5}})
    {:ok, view, _html} = dashboard(ctx)
    assert has_element?(view, "#notification-bell-count", "1")

    view |> with_target("#notification-bell") |> render_hook("load", %{})
    assert has_element?(view, "#notification-bell-item-#{n.id}", "Ping 5")

    view |> element("#notification-bell-item-#{n.id}-mark-read") |> render_click()
    refute has_element?(view, "#notification-bell-count")
    refute has_element?(view, "#notification-bell-item-#{n.id}-mark-read")
  end

  test "mark all read clears every unread notification", ctx do
    for _ <- 1..3, do: notification_fixture(ctx.user, ctx.account)
    {:ok, view, _html} = dashboard(ctx)

    view |> element("#notification-bell-mark-all") |> render_click()
    refute has_element?(view, "#notification-bell-count")
  end

  test "a forged mark read of another user's notification marks nothing", ctx do
    other = user_fixture()
    account_user_fixture(other, ctx.account)
    theirs = notification_fixture(other, ctx.account)
    {:ok, view, _html} = dashboard(ctx)

    view |> with_target("#notification-bell") |> render_hook("mark_read", %{"id" => theirs.id})
    other_scope = GoodBase.AuthorizationFixtures.account_scope_fixture(other, ctx.account)

    assert {:ok, %{notification: %{read_at: nil}}} =
             Notifications.fetch_notification(other_scope, theirs.id)
  end

  test "more than 99 unread shows 99+", ctx do
    now = DateTime.utc_now()

    rows =
      for _ <- 1..120 do
        %{
          account_id: ctx.account.id,
          user_id: ctx.user.id,
          kind: "fixture:ping",
          in_app: :immediate,
          email: :off,
          inserted_at: now
        }
      end

    Repo.insert_all(Notification, rows)
    {:ok, view, _html} = dashboard(ctx)
    assert has_element?(view, "#notification-bell-count", "99+")
  end

  test "an empty panel says so", ctx do
    {:ok, view, _html} = dashboard(ctx)
    view |> with_target("#notification-bell") |> render_hook("load", %{})
    assert has_element?(view, "#notification-bell-empty")
  end

  test "pages outside an account have no bell", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/users/settings")
    refute has_element?(view, "#notification-bell")
  end
end
