defmodule GoodBase.AnalyticsWeb.TrackingTest do
  # Not async: the beacon records through GoodAnalytics' own processes, which
  # share the test's connection.
  use GoodBaseWeb.ConnCase, async: false

  alias GoodBase.Analytics

  defp post_beacon(conn, payload) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post("/ga/t/event", Jason.encode!(payload))
  end

  defp event_urls(workspace_id) do
    for event <- GoodAnalytics.list_events(workspace_id), do: event.url
  end

  describe "the beacon" do
    test "records a page view in the app workspace", %{conn: conn} do
      conn = post_beacon(conn, %{event_type: "pageview", url: "https://app.test/pricing"})

      assert json_response(conn, 200) == %{"status" => "ok"}
      assert event_urls(Analytics.app_workspace_id()) == ["https://app.test/pricing"]
    end

    test "ignores a workspace the payload names", %{conn: conn} do
      forged = Ecto.UUID.generate()

      post_beacon(conn, %{
        event_type: "custom",
        event_name: "forged",
        url: "https://app.test/",
        workspace_id: forged
      })

      assert event_urls(forged) == []
      assert event_urls(Analytics.app_workspace_id()) == ["https://app.test/"]
    end
  end

  describe "a page" do
    test "loads the client in <head> and sets the visitor cookie", %{conn: conn} do
      conn = get(conn, "/")

      scripts =
        conn
        |> html_response(200)
        |> LazyHTML.from_document()
        |> LazyHTML.query("head script[src]")
        |> LazyHTML.attribute("src")

      assert "/ga/js/good-analytics.js" in scripts
      assert %{"_ga_anon" => %{http_only: true}} = conn.resp_cookies
    end

    test "keeps the app's referrer policy", %{conn: conn} do
      assert conn |> get("/") |> get_resp_header("referrer-policy") == [
               "strict-origin-when-cross-origin"
             ]
    end
  end

  describe "the client scripts" do
    test "are served under /ga/js", %{conn: conn} do
      conn = get(conn, "/ga/js/good-analytics.js")

      assert response(conn, 200) =~ "window.GoodAnalytics = GA"
    end

    test "leave the library's other static files out", %{conn: conn} do
      assert get(conn, "/ga/js/test/good-analytics.behavior.mjs").status == 404
    end
  end
end
