defmodule GoodBaseWeb.Features.NotificationsTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBase.NotificationsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.{Notifications, Repo}

  @moduletag unit: "notifications.mark_read"

  setup :register_and_log_in_user

  setup %{user: user} do
    account = account_fixture()
    account_user_fixture(user, account, :member)
    other = user_fixture()
    account_user_fixture(other, account, :member)

    %{
      account: account,
      mine: for(_ <- 1..2, do: notification_fixture(user, account)),
      theirs: notification_fixture(other, account)
    }
  end

  @tag outcome: :success
  test "Mark all read marks only the person's own", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/dashboard/accounts/#{ctx.account.slug}/notifications")

    run_unit(ctx, [max_queries: 19], fn ->
      view |> element("#notifications-mark-all") |> render_click()
      render(view)
    end)

    assert Enum.all?(ctx.mine, &read?/1)
    refute read?(ctx.theirs)
  end

  @tag outcome: :success
  test "marking one leaves the others unread", %{mine: [first, second]} = ctx do
    scope = account_scope_fixture(ctx.user, ctx.account)

    run_unit(ctx, [max_queries: 6], fn ->
      assert {:ok, 1} = Notifications.mark_read(scope, %{ids: [first.id, ctx.theirs.id]})
    end)

    assert read?(first)
    refute read?(second)
    refute read?(ctx.theirs)
  end

  @tag outcome: :invalid
  test "a malformed ID marks nothing", %{mine: [first, second]} = ctx do
    scope = account_scope_fixture(ctx.user, ctx.account)

    run_unit(ctx, [max_queries: 0], fn ->
      assert {:error, {:invalid, :ids}} =
               Notifications.mark_read(scope, %{ids: [first.id, "not-an-id"]})
    end)

    refute read?(first)
    refute read?(second)
  end

  defp read?(notification), do: Repo.reload(notification).read_at != nil
end
