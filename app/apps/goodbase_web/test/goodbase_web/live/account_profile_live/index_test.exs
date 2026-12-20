defmodule GoodBaseWeb.AccountProfileLive.IndexTest do
  use GoodBaseWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias GoodBase.AccountProfilesFixtures
  alias GoodBase.Spending.Ledger

  test "account dashboard stays readable with both external surfaces off", %{conn: conn} do
    ctx = AccountProfilesFixtures.install!()

    for key <- ["api", "mcp"] do
      GoodBase.Repo.insert!(%GoodBase.AccountProfiles.Override{
        key: key,
        value: %{"value" => "deny"}
      })
    end

    conn = log_in_user(conn, ctx.member.user)
    {:ok, view, _} = live(conn, "/dashboard/accounts/#{ctx.account.slug}/profile")
    assert has_element?(view, "#profile-usage", "Exports")
    refute has_element?(view, "#profile-command")
  end

  test "only live spending viewers see own-account balances with no operator actions", %{
    conn: conn
  } do
    ctx = AccountProfilesFixtures.install!()
    path = "/dashboard/accounts/#{ctx.account.slug}/profile?account_id=#{ctx.other.id}"
    {:ok, member, _} = live(log_in_user(conn, ctx.member.user), path)
    refute has_element?(member, "#spending-summary")
    owner = GoodBase.AccountsFixtures.user_fixture()
    GoodBase.AccountsFixtures.account_user_fixture(owner, ctx.account, :owner)
    {:ok, view, _} = live(log_in_user(conn, owner), path)
    assert has_element?(view, "#spending-summary", "Monthly spending")
    assert has_element?(view, "#spending-categories td[data-label=Remaining]")
    refute has_element?(view, "#monthly-policy")
    refute has_element?(view, "#spending-pause")
  end

  test "an installation operator without spending permission sees no member balances", %{
    conn: conn
  } do
    ctx = AccountProfilesFixtures.install!()
    GoodBase.AccountsFixtures.account_user_fixture(ctx.operator.user, ctx.account, :member)

    {:ok, view, _} =
      live(
        log_in_user(conn, ctx.operator.user),
        "/dashboard/accounts/#{ctx.account.slug}/profile"
      )

    refute has_element?(view, "#spending-summary")
  end

  test "both open panels refresh when a temporary ceiling expires", %{conn: conn} do
    ctx = AccountProfilesFixtures.install!()
    owner = GoodBase.AccountsFixtures.user_fixture()
    GoodBase.AccountsFixtures.account_user_fixture(owner, ctx.account, :owner)

    override =
      GoodBase.Repo.insert!(%GoodBase.AccountProfiles.Override{
        account_id: ctx.account.id,
        key: "spending.monthly.total",
        value: %{"value" => 123_000_000},
        expires_at: DateTime.add(Ledger.now(), 3600)
      })

    {:ok, member, _} =
      live(log_in_user(conn, owner), "/dashboard/accounts/#{ctx.account.slug}/profile")

    {:ok, admin, _} =
      live(
        log_in_user(conn, ctx.operator.user),
        "/admin/account-profiles?account_id=#{ctx.account.id}"
      )

    admin |> element("button[phx-value-name=spending]") |> render_click()
    for view <- [member, admin], do: assert(has_element?(view, "#spending-categories", "$0.123"))

    GoodBase.Repo.update!(
      Ecto.Changeset.change(override, expires_at: DateTime.add(Ledger.now(), -1))
    )

    for view <- [member, admin] do
      timer = :sys.get_state(view.pid).socket.assigns.spending_timer
      assert is_reference(timer)
      send(view.pid, {:timeout, timer, :refresh_spending})
      refute has_element?(view, "#spending-categories", "$0.123")
      assert has_element?(view, "#spending-categories", "Unlimited")
    end
  end
end
