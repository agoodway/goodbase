defmodule GoodBase.AnalyticsWeb.AccountLiveTest do
  # Not async: GoodAnalytics' processes share the test's connection.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.Scope
  alias GoodBase.Analytics

  setup do
    [account, other] = [account_fixture(), account_fixture()]
    [admin, member] = [user_fixture(), user_fixture()]
    account_user_fixture(admin, account, :admin)
    account_user_fixture(admin, other, :admin)
    account_user_fixture(member, account, :member)
    %{account: account, other: other, admin: admin, member: member}
  end

  defp path(account), do: "/dashboard/accounts/#{account.slug}/analytics"

  defp event_rows(html) do
    for row <-
          html
          |> LazyHTML.from_document()
          |> LazyHTML.query("#analytics-report-events-list tbody tr") do
      row |> LazyHTML.query("td") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end
  end

  test "an admin sees this account's events only, without sources or engagement", c do
    :ok = Analytics.track(account_scope_fixture(c.member, c.account), "report_exported")
    :ok = Analytics.track(account_scope_fixture(c.admin, c.other), "other_account_event")
    # In the app workspace only.
    :ok = Analytics.track(Scope.for_user(c.member), "app_only_event")

    {:ok, view, html} = c.conn |> log_in_user(c.admin) |> live(path(c.account))
    html = render_async(view) <> html

    assert event_rows(html) == [["report_exported", "1"]]
    assert html =~ ~s(id="analytics-report-entry_pages")
    refute html =~ ~s(id="analytics-report-sources")
    refute html =~ "Avg. session"
    assert html =~ ~s(href="#{path(c.account)}")
  end

  test "a member without analytics:view is sent away and gets no sidebar item", c do
    conn = log_in_user(c.conn, c.member)

    assert {:error, {:redirect, %{to: to}}} = live(conn, path(c.account))
    assert to == "/dashboard/accounts/#{c.account.slug}"

    {:ok, _view, html} = live(conn, to)
    refute html =~ path(c.account)
  end
end
