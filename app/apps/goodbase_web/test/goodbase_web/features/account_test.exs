defmodule GoodBaseWeb.Features.AccountTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts

  @moduletag unit: "account.update_settings"

  setup :register_and_log_in_user

  setup %{user: user} do
    account = account_fixture()
    account_user_fixture(user, account, :admin)
    %{account: account, other: account_fixture()}
  end

  @tag outcome: :success
  test "the page saves the time zone", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/dashboard/accounts/#{ctx.account.slug}/settings")
    run_unit(ctx, [max_queries: 19], fn -> save(view, "America/Chicago") end)
    assert zone(ctx.account) == "America/Chicago"
    assert zone(ctx.other) == "Etc/UTC"
  end

  @tag outcome: :invalid
  test "an unknown time zone changes nothing", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/dashboard/accounts/#{ctx.account.slug}/settings")
    run_unit(ctx, [max_queries: 15], fn -> save(view, "Mars/Olympus") end)
    assert zone(ctx.account) == "Etc/UTC"
  end

  @tag outcome: :rejected
  test "someone who can't manage the account changes nothing", ctx do
    member = user_fixture()
    account_user_fixture(member, ctx.account, :member)
    scope = account_scope_fixture(member, ctx.account)

    run_unit(ctx, [max_queries: 9], fn ->
      assert {:error, :unauthorized} =
               Accounts.update_account_settings(scope, %{"time_zone" => "America/Chicago"})
    end)

    assert zone(ctx.account) == "Etc/UTC"
  end

  defp save(view, zone) do
    render_submit(view, "save", %{"account" => %{"time_zone" => zone}})
    render(view)
  end

  defp zone(account), do: Accounts.get_account(account.id).time_zone
end
