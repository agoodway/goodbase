defmodule GoodBaseWeb.DashboardLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  describe "account dashboard" do
    setup :register_and_log_in_user

    setup %{user: user} do
      account = account_fixture(%{name: "Acme Corp"})
      account_user_fixture(user, account, :owner)
      %{account: account}
    end

    test "renders the account inside the dashboard layout", %{conn: conn, account: account} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/accounts/#{account.slug}")

      assert has_element?(view, "#dashboard-account-name", "Acme Corp")
      assert has_element?(view, "#account-switcher", "Acme Corp")
      assert has_element?(view, "nav[aria-label=Breadcrumb]", "Dashboard")
    end

    test "remembers the account as the last visited one", %{conn: conn, account: account} do
      conn = get(conn, ~p"/dashboard/accounts/#{account.slug}")
      assert get_session(conn, :last_account_id) == account.id
    end

    test "lists every account in the switcher when the user has several", ctx do
      other = account_fixture(%{name: "Globex"})
      account_user_fixture(ctx.user, other)

      {:ok, view, _html} = live(ctx.conn, ~p"/dashboard/accounts/#{ctx.account.slug}")

      assert has_element?(view, "#account-switcher-#{ctx.account.id}")
      assert has_element?(view, "#account-switcher-#{other.id} a[href$='/#{other.slug}']")
    end

    test "redirects away from an account the user does not belong to", %{conn: conn} do
      other = account_fixture()

      assert {:error, {:redirect, %{to: "/dashboard"}}} =
               live(conn, ~p"/dashboard/accounts/#{other.slug}")
    end
  end

  describe "navigation" do
    test "the site-wide menu is left out, so the dashboard nav is the only one", %{conn: conn} do
      %{conn: conn, user: user} = register_and_log_in_user(%{conn: conn})
      account = account_fixture()
      account_user_fixture(user, account, :owner)

      html =
        conn
        |> get(~p"/dashboard/accounts/#{account.slug}")
        |> html_response(200)
        |> LazyHTML.from_document()

      assert html |> LazyHTML.query("#root-menu") |> Enum.count() == 0
    end

    test "the user menu links a superadmin to the debug log", %{conn: conn} do
      %{conn: conn, user: user} = register_and_log_in_superadmin(%{conn: conn})
      account = account_fixture()
      account_user_fixture(user, account, :owner)

      {:ok, view, _html} = live(conn, ~p"/dashboard/accounts/#{account.slug}")

      assert has_element?(view, "#dashboard-debug-log-link[href='/admin/debug-log']")
    end

    test "the user menu has no debug log link for other users", %{conn: conn} do
      %{conn: conn, user: user} = register_and_log_in_user(%{conn: conn})
      account = account_fixture()
      account_user_fixture(user, account, :owner)

      {:ok, view, _html} = live(conn, ~p"/dashboard/accounts/#{account.slug}")

      refute has_element?(view, "#dashboard-debug-log-link")
    end
  end

  test "an account id in the URL is not an address", %{conn: conn} do
    %{conn: conn, user: user} = register_and_log_in_user(%{conn: conn})
    account = account_fixture()
    account_user_fixture(user, account, :owner)

    assert {:error, {:redirect, %{to: "/dashboard"}}} =
             live(conn, "/dashboard/accounts/#{account.id}")
  end

  test "requires a logged-in user", %{conn: conn} do
    account = account_fixture()

    assert {:error, {:redirect, %{to: "/users/log-in"}}} =
             live(conn, ~p"/dashboard/accounts/#{account.slug}")
  end
end
