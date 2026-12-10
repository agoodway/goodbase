defmodule GoodBase.AnalyticsWeb.AdminLiveTest do
  # Not async: GoodAnalytics' processes share the test's connection.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.Scope
  alias GoodBase.Analytics

  # {label, value} of each row of one of the report's ranked lists.
  defp rows(html, list) do
    for row <-
          html
          |> LazyHTML.from_document()
          |> LazyHTML.query("#analytics-report-#{list}-list tbody tr") do
      [label, value] =
        row |> LazyHTML.query("td") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

      {label, value}
    end
  end

  # The chart's values, from the table screen readers get.
  defp chart(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("#analytics-report-chart td")
    |> Enum.map(&LazyHTML.text/1)
  end

  test "a user who is not a superadmin gets a 404", %{conn: conn} do
    conn = log_in_user(conn, user_fixture())
    assert_error_sent(404, fn -> get(conn, "/admin/analytics") end)
  end

  describe "a superadmin" do
    setup :register_and_log_in_superadmin

    test "sees the app workspace's custom events, not an account's own", %{conn: conn} do
      member = user_fixture()
      account = account_fixture()
      account_user_fixture(member, account, :member)

      app_scope = Scope.for_user(member)
      :ok = Analytics.track(app_scope, "report_exported")
      :ok = Analytics.track(app_scope, "report_exported")
      :ok = Analytics.track(app_scope, "invite_sent")

      :ok =
        Analytics.track_account_copy(account_scope_fixture(member, account), "custom", %{
          event_name: "account_only"
        })

      {:ok, view, _html} = live(conn, "/admin/analytics")
      html = render_async(view)

      assert rows(html, "events") == [{"report_exported", "2"}, {"invite_sent", "1"}]

      view |> element("#analytics-report-range-7d") |> render_click()
      view |> element("#analytics-report-metric-events") |> render_click()
      html = render_async(view)

      # Seven days, today's last.
      assert chart(html) == ~w(0 0 0 0 0 0 3)
      assert html =~ "Custom events per day"
    end
  end
end
