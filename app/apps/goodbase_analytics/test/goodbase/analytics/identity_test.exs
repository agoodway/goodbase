defmodule GoodBase.Analytics.IdentityTest do
  # Not async: GoodAnalytics' processes share the test's connection.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Analytics

  # A visitor's browser: loads a page, which sets the tracking cookies, then
  # sends the page view the browser client would.
  defp browse(conn, url) do
    conn = conn |> get("/") |> recycle()

    conn
    |> put_req_header("content-type", "application/json")
    |> post("/ga/t/event", Jason.encode!(%{event_type: "pageview", url: url}))

    conn
  end

  defp log_in(conn, user) do
    {token, _hashed} = generate_user_magic_link_token(user)
    post(conn, ~p"/users/log-in", %{"user" => %{"token" => token}})
  end

  defp history(user) do
    visitor = GoodAnalytics.get_visitor_by_external_id(Analytics.app_workspace_id(), user.id)
    assert visitor, "no visitor is identified as the user"
    assert visitor.person_email == user.email

    for event <- GoodAnalytics.visitor_timeline(visitor.id), do: {event.event_type, event.url}
  end

  test "a log-in joins the browser's page views to the user", %{conn: conn} do
    user = user_fixture()

    conn |> browse("https://app.test/pricing") |> log_in(user)

    assert {"pageview", "https://app.test/pricing"} in history(user)
  end

  test "a sign-up records a lead, joined to the page views at the first log-in", %{conn: conn} do
    conn = browse(conn, "https://app.test/pricing")
    email = unique_user_email()

    {:ok, view, _html} = live(conn, ~p"/users/register")
    view |> form("#registration_form", user: %{email: email}) |> render_submit()

    user = GoodBase.Accounts.get_user_by_email(email)
    assert Enum.map(history(user), &elem(&1, 0)) == ["lead"]

    log_in(conn, user)

    assert Enum.sort(Enum.map(history(user), &elem(&1, 0))) == ["lead", "pageview"]
  end

  test "another browser's page views stay apart", %{conn: conn} do
    user = user_fixture()
    browse(build_conn(), "https://app.test/someone-else")

    conn |> browse("https://app.test/pricing") |> log_in(user)

    refute {"pageview", "https://app.test/someone-else"} in history(user)
  end
end
