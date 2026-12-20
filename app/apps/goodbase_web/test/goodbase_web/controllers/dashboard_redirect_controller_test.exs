defmodule GoodBaseWeb.DashboardRedirectControllerTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures

  describe "GET /dashboard" do
    setup :register_and_log_in_user

    test "redirects to the user's first account", %{conn: conn, user: user} do
      beta = account_fixture(%{name: "Beta"})
      alpha = account_fixture(%{name: "Alpha"})
      account_user_fixture(user, beta)
      account_user_fixture(user, alpha)

      assert redirected_to(get(conn, ~p"/dashboard")) == ~p"/dashboard/accounts/#{alpha.slug}"
    end

    test "redirects to the last visited account", %{conn: conn, user: user} do
      beta = account_fixture(%{name: "Beta"})
      alpha = account_fixture(%{name: "Alpha"})
      account_user_fixture(user, beta)
      account_user_fixture(user, alpha)

      conn = conn |> get(~p"/dashboard/accounts/#{beta.slug}") |> get(~p"/dashboard")

      assert redirected_to(conn) == ~p"/dashboard/accounts/#{beta.slug}"
    end

    test "sends a user with no accounts home with an error", %{conn: conn} do
      conn = get(conn, ~p"/dashboard")

      assert redirected_to(conn) == ~p"/"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "any accounts"
    end
  end

  test "requires a logged-in user", %{conn: conn} do
    assert redirected_to(get(conn, ~p"/dashboard")) == ~p"/users/log-in"
  end
end
