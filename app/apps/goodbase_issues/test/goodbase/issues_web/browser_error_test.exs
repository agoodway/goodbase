defmodule GoodBase.IssuesWeb.BrowserErrorTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.Issues
  alias GoodBase.Issues.LocalWriter

  setup do
    original = Application.get_all_env(:goodbase_issues)

    Application.put_env(:goodbase_issues, :local_enabled, true)
    Application.put_env(:goodbase_issues, :browser_enabled, true)
    Application.put_env(:goodbase_issues, :cloud_enabled, false)

    start_supervised!(LocalWriter)

    on_exit(fn ->
      for {key, _val} <- Application.get_all_env(:goodbase_issues) do
        Application.delete_env(:goodbase_issues, key)
      end

      for {key, val} <- original do
        Application.put_env(:goodbase_issues, key, val)
      end
    end)

    :ok
  end

  describe "static asset and root layout integration" do
    test "serves reporter.js at /gi/js/reporter.js", %{conn: conn} do
      resp = get(conn, "/gi/js/reporter.js")
      assert resp.status == 200
      assert resp.resp_body =~ "GoodIssuesReporter"
      assert resp.resp_body =~ "autoInit"
    end

    test "renders meta config and deferred script in root layout when enabled", %{conn: conn} do
      Application.put_env(:goodbase_issues, :release, "v1.4.2")
      user = user_fixture()
      html = conn |> log_in_user(user) |> get("/") |> html_response(200)
      doc = LazyHTML.from_document(html)

      [content] =
        doc
        |> LazyHTML.query(~s|head meta[name="goodissues-reporter"]|)
        |> LazyHTML.attribute("content")

      assert Jason.decode!(content) == %{
               "endpoint" => "/gi/errors",
               "release" => "v1.4.2",
               "context" => %{"user_id" => user.id}
             }

      refute Enum.empty?(LazyHTML.query(doc, ~s|head script[src="/gi/js/reporter.js"][defer]|))
    end

    test "omits meta and script when browser reporting is disabled", %{conn: conn} do
      Application.put_env(:goodbase_issues, :browser_enabled, false)
      html = conn |> get("/") |> html_response(200)
      doc = LazyHTML.from_document(html)

      assert Enum.empty?(LazyHTML.query(doc, ~s|head meta[name="goodissues-reporter"]|))
      assert Enum.empty?(LazyHTML.query(doc, ~s|head script[src="/gi/js/reporter.js"]|))
    end
  end

  describe "POST /gi/errors/report" do
    test "accepts same-origin JSON beacon, sanitizes URLs and context, and stores locally", %{
      conn: conn
    } do
      user = user_fixture()

      payload = %{
        "type" => "error",
        "name" => "TypeError",
        "message" => "TypeError: Cannot read properties of undefined",
        "source" => "https://app.example.com/assets/app.js?token=secret#frag",
        "line" => 120,
        "col" => 14,
        "url" => "https://user:pass@app.example.com/checkout?session=xyz#pay",
        "viewport" => "1280x720",
        "language" => "en-US",
        "timezone" => "America/New_York",
        "stack" =>
          "TypeError: boom\n    at submit (https://app.example.com/assets/app.js:120:14)",
        "context" => %{
          "user_id" => user.id,
          "password" => "hunter2",
          "step" => "payment"
        }
      }

      resp =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("sec-fetch-site", "same-origin")
        |> put_req_header("x-forwarded-for", "203.0.113.42")
        |> post("/gi/errors/report", Jason.encode!(payload))

      assert json_response(resp, 200) == %{"status" => "ok"}
      # Returned conn must reflect the consumed body so HTTP/1.1 keep-alive sockets stay in sync.
      assert {:ok, "", _conn} = Plug.Conn.read_body(resp)
      :ok = LocalWriter.flush()

      assert [error] = Issues.list_errors()
      assert error.source == "browser"
      assert error.kind == "javascript_uncaught"
      assert error.source_function == "(browser)"
      assert error.source_line == "https://app.example.com/assets/app.js:120:14"

      assert [occ] = Issues.list_occurrences(error.id)
      assert occ.user_id == user.id
      assert occ.context["error_name"] == "TypeError"
      assert occ.context["viewport"] == "1280x720"
      assert occ.context["language"] == "en-US"
      assert occ.context["timezone"] == "America/New_York"
      assert occ.context["url"] == "https://app.example.com/checkout"
      assert occ.context["remote_ip"] == "203.0.113.42"
      assert occ.context["client"]["password"] == "[FILTERED]"
      assert occ.context["client"]["step"] == "payment"
    end

    test "ignores cross-site, missing Sec-Fetch-Site, non-JSON, and oversized beacons with 200",
         %{
           conn: conn
         } do
      valid_body = Jason.encode!(%{"type" => "error", "message" => "boom"})

      # Cross-site rejected silently.
      resp1 =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("sec-fetch-site", "cross-site")
        |> post("/gi/errors/report", valid_body)

      assert json_response(resp1, 200) == %{"status" => "ok"}

      # Missing Sec-Fetch-Site rejected silently.
      resp2 =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> post("/gi/errors/report", valid_body)

      assert json_response(resp2, 200) == %{"status" => "ok"}

      # Non-JSON rejected silently.
      resp3 =
        build_conn()
        |> put_req_header("content-type", "text/plain")
        |> put_req_header("sec-fetch-site", "same-origin")
        |> post("/gi/errors/report", valid_body)

      assert json_response(resp3, 200) == %{"status" => "ok"}

      # Oversized payload (> 64KB) rejected silently.
      oversized = Jason.encode!(%{"type" => "error", "message" => String.duplicate("x", 70_000)})

      resp4 =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> put_req_header("sec-fetch-site", "same-origin")
        |> post("/gi/errors/report", oversized)

      assert json_response(resp4, 200) == %{"status" => "ok"}
      assert Plug.Conn.get_resp_header(resp4, "connection") == ["close"]

      :ok = LocalWriter.flush()
      assert Issues.list_errors() == []
    end

    test "rate limits browser beacons per client IP while staying beacon-safe 200" do
      original_rate_limit = Application.get_env(:goodbase, GoodBase.RateLimit)

      on_exit(fn ->
        if is_nil(original_rate_limit) do
          Application.delete_env(:goodbase, GoodBase.RateLimit)
        else
          Application.put_env(:goodbase, GoodBase.RateLimit, original_rate_limit)
        end

        GoodBase.RateLimit.reset()
      end)

      Application.put_env(
        :goodbase,
        GoodBase.RateLimit,
        enabled: true,
        buckets: [browser_errors_ip: [window_seconds: 60, limit: 2]]
      )

      GoodBase.RateLimit.reset()

      body = Jason.encode!(%{"type" => "error", "message" => "looping js error"})

      post_beacon = fn ip ->
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> put_req_header("sec-fetch-site", "same-origin")
        |> put_req_header("x-forwarded-for", ip)
        |> post("/gi/errors/report", body)
      end

      assert json_response(post_beacon.("198.51.100.10"), 200) == %{"status" => "ok"}
      assert json_response(post_beacon.("198.51.100.10"), 200) == %{"status" => "ok"}

      # 3rd request from the same IP is silently dropped (still beacon-safe 200, connection: close).
      limited = post_beacon.("198.51.100.10")
      assert json_response(limited, 200) == %{"status" => "ok"}
      assert Plug.Conn.get_resp_header(limited, "connection") == ["close"]

      :ok = LocalWriter.flush()
      assert [error] = Issues.list_errors()
      assert error.occurrence_count == 2

      # A different IP still succeeds under its own bucket.
      assert json_response(post_beacon.("198.51.100.11"), 200) == %{"status" => "ok"}
      :ok = LocalWriter.flush()
      assert [updated] = Issues.list_errors()
      assert updated.occurrence_count == 3
    end

    test "returns 404 for unknown subpaths under /gi/errors", %{conn: conn} do
      resp = get(conn, "/gi/errors/other")
      assert json_response(resp, 404) == %{"status" => "not_found"}
    end
  end
end
