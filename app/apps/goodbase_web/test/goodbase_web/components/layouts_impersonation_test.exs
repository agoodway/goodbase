defmodule GoodBaseWeb.LayoutsImpersonationTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures

  setup do
    [account_a, account_b] = [account_fixture(), account_fixture()]
    [admin, member] = [user_fixture(), user_fixture()]
    account_user_fixture(admin, account_a, :admin)
    account_user_fixture(admin, account_b, :admin)
    account_user_fixture(member, account_a, :member)

    conn =
      build_conn()
      |> log_in_user(admin)
      |> post(~p"/dashboard/accounts/#{account_a.slug}/impersonation", %{"user_id" => member.id})
      |> recycle()

    %{conn: conn, account_a: account_a, account_b: account_b, admin: admin, member: member}
  end

  defp page(conn, path), do: conn |> get(path) |> html_response(200) |> LazyHTML.from_document()
  defp text(html, selector), do: html |> LazyHTML.query(selector) |> LazyHTML.text()
  defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()

  test "the dashboard top bar shows the impersonation chip and the target in the menu", c do
    html = page(c.conn, ~p"/dashboard/accounts/#{c.account_a.slug}")

    assert count(html, "header #impersonation-chip") == 1
    assert text(html, "#impersonation-target") == c.member.email
    assert text(html, "#impersonation-time-left") == "60 minutes left"
    assert count(html, ~s|#stop-impersonating[href="/impersonation"][data-method="delete"]|) == 1
    assert String.trim(text(html, "#dashboard-user-menu-identity")) == c.member.email
    assert count(html, ~s|a[href="/users/settings"]|) == 0
  end

  test "the account switcher lists the impersonator's own accounts", c do
    html = page(c.conn, ~p"/dashboard/accounts/#{c.account_a.slug}")

    assert count(html, "#account-switcher-#{c.account_b.id}") == 1
  end

  test "another account shows no impersonation chip", c do
    html = page(c.conn, ~p"/dashboard/accounts/#{c.account_b.slug}")

    assert count(html, "#impersonation-chip") == 0
    assert count(html, "#sidebar-settings") == 1
  end

  test "an installation impersonation shows the chip in the site-wide top bar", c do
    conn =
      build_conn()
      |> log_in_user(superadmin_fixture())
      |> post(~p"/admin/users/#{c.member.id}/impersonation")
      |> recycle()

    html = page(conn, ~p"/")

    assert count(html, "#root-menu #impersonation-chip") == 1
    assert text(html, "#impersonation-target") == c.member.email
    assert count(html, ~s|#root-menu a[href="/users/settings"]|) == 0
  end
end
