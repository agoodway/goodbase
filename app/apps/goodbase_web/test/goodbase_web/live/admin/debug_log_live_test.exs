defmodule GoodBaseWeb.Admin.DebugLogLiveTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.DebugLogFixtures
  import Phoenix.LiveViewTest

  defp at(hour, minute \\ 0, second \\ 0),
    do: DateTime.new!(~D[2026-12-01], Time.new!(hour, minute, second, {0, 6}))

  defp row(entry), do: "#debug-log-entries #entry-#{entry.id}"

  defp row_count(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#debug-log-entries > tr")
    |> Enum.count()
  end

  defp menu_link?(conn) do
    conn
    |> get(~p"/")
    |> html_response(200)
    |> LazyHTML.from_document()
    |> LazyHTML.query(~s|a[href="/admin/debug-log"]|)
    |> Enum.count() > 0
  end

  describe "access" do
    test "signed-out users go to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/admin/debug-log")

      assert {:error, {:redirect, %{to: "/users/log-in"}}} =
               live(conn, ~p"/admin/debug-log/#{Ecto.UUID.generate()}")
    end

    test "non-superadmins get a 404", %{conn: conn} do
      %{conn: conn} = register_and_log_in_user(%{conn: conn})
      entry = entry_fixture()

      assert_error_sent 404, fn -> get(conn, ~p"/admin/debug-log") end
      assert_error_sent 404, fn -> get(conn, ~p"/admin/debug-log/#{entry.id}") end
    end

    test "the menu link is shown only to superadmins", %{conn: conn} do
      refute menu_link?(conn)
      refute menu_link?(register_and_log_in_user(%{conn: conn}).conn)
      assert menu_link?(register_and_log_in_superadmin(%{conn: conn}).conn)
    end
  end

  describe "index" do
    setup :register_and_log_in_superadmin

    test "the site-wide menu is left out, so the admin nav is the only one", %{conn: conn} do
      html = conn |> get(~p"/admin/debug-log") |> html_response(200) |> LazyHTML.from_document()

      assert html |> LazyHTML.query("#root-menu") |> Enum.count() == 0
      assert html |> LazyHTML.query("#debug-log-link") |> Enum.count() == 0
      assert html |> LazyHTML.query("#admin-nav") |> Enum.count() == 1
    end

    test "uses the admin layout with Debug log as the current page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/debug-log")

      assert has_element?(view, "#admin-title", "Debug log")
      assert has_element?(view, ~s|#admin-nav-debug_log[aria-current="page"]|)
    end

    test "lists entries newest first", %{conn: conn} do
      older = entry_fixture(occurred_at: at(10), event: "my_app.a.stop", level: "info")
      newer = entry_fixture(occurred_at: at(11), event: "my_app.b.exception", level: "error")

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log")

      assert has_element?(view, "#debug-log-entries")
      assert has_element?(view, row(older), "my_app.a.stop")
      assert has_element?(view, row(newer), "my_app.b.exception")
      assert has_element?(view, row(newer), "2026-12-01 11:00:00")
      assert has_element?(view, "#debug-log-entries > tr:first-child#entry-#{newer.id}")
      assert has_element?(view, ~s|#{row(newer)} a[href="/admin/debug-log/#{newer.id}"]|)
      refute has_element?(view, "#debug-log-empty")
    end

    test "shows the account name, the raw id of a deleted account, and a dash for none",
         %{conn: conn} do
      account = account_fixture(name: "Acme Corp")
      gone_id = Ecto.UUID.generate()
      named = entry_fixture(account_id: account.id)
      deleted = entry_fixture(account_id: gone_id)
      none = entry_fixture()

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log")

      assert has_element?(view, row(named), "Acme Corp")
      assert has_element?(view, row(deleted), gone_id)
      assert has_element?(view, "#{row(none)} [data-role=account]", "—")
    end

    test "the event filter narrows the list", %{conn: conn} do
      match = entry_fixture(event: "my_app.a.stop")
      other = entry_fixture(event: "my_app.b.stop")

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log?event=eq.my_app.a.stop")

      assert has_element?(view, row(match))
      refute has_element?(view, row(other))
    end

    test "the level filter narrows the list", %{conn: conn} do
      match = entry_fixture(level: "error")
      other = entry_fixture(level: "info")

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log?level=eq.error")

      assert has_element?(view, row(match))
      refute has_element?(view, row(other))
    end

    test "the account filter narrows the list", %{conn: conn} do
      account_id = Ecto.UUID.generate()
      match = entry_fixture(account_id: account_id)
      other = entry_fixture(account_id: Ecto.UUID.generate())

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log?account=eq.#{account_id}")

      assert has_element?(view, row(match))
      refute has_element?(view, row(other))
    end

    test "the correlation filter narrows the list", %{conn: conn} do
      match = entry_fixture(correlation_id: "req-1")
      other = entry_fixture(correlation_id: "req-2")

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log?correlation=eq.req-1")

      assert has_element?(view, row(match))
      refute has_element?(view, row(other))
    end

    test "the from and to filters narrow the list, read as UTC", %{conn: conn} do
      before = entry_fixture(occurred_at: at(9, 59, 59))
      first = entry_fixture(occurred_at: at(10))
      last = entry_fixture(occurred_at: at(12, 0, 30))
      later = entry_fixture(occurred_at: at(12, 1))

      {:ok, view, _html} =
        live(
          conn,
          "/admin/debug-log?from=gte.2026-12-01T10:00:00&to=lte.2026-12-01T12:00:00"
        )

      refute has_element?(view, row(before))
      assert has_element?(view, row(first))
      assert has_element?(view, row(last))
      refute has_element?(view, row(later))
    end

    test "a to time given to the second ends with that second", %{conn: conn} do
      within = entry_fixture(occurred_at: DateTime.add(at(12, 0, 30), 500_000, :microsecond))
      later = entry_fixture(occurred_at: at(12, 0, 31))

      {:ok, view, _html} = live(conn, "/admin/debug-log?to=lte.2026-12-01T12:00:30Z")

      assert has_element?(view, row(within))
      refute has_element?(view, row(later))
    end

    test "bad filter values are ignored", %{conn: conn} do
      entry = entry_fixture()

      for qs <- [
            "account=eq.not-a-uuid",
            "from=gte.garbage",
            "to=lte.2026-13-99",
            "from=gte.-9999-01-01T00:00:00Z",
            "to=lte.-9999-01-01T00:00:00Z",
            "from=gte.2100-01-01T00:00:00-05:00",
            "to=lte.",
            "level=eq.bogus",
            "level=eq.",
            "event[]=a",
            "correlation[x]=1",
            "nonsense=1",
            "correlation=eq.%00",
            "event=eq.a%00b"
          ] do
        {:ok, view, _html} = live(conn, "/admin/debug-log?" <> qs)
        assert has_element?(view, "#debug-log-entries")
        assert has_element?(view, row(entry)), "expected the entry with ?#{qs}"
      end
    end

    test "a bad filter is dropped and the others still apply", %{conn: conn} do
      match = entry_fixture(level: "error")
      other = entry_fixture(level: "info")

      {:ok, view, _html} = live(conn, "/admin/debug-log?account=eq.not-a-uuid&level=eq.error")

      assert has_element?(view, row(match))
      refute has_element?(view, row(other))
    end

    test "an operator the filter does not offer is ignored", %{conn: conn} do
      error = entry_fixture(level: "error", account_id: Ecto.UUID.generate())
      info = entry_fixture(level: "info")

      for qs <- [
            "level=neq.error",
            "account=ilike.#{error.account_id}",
            "correlation=like.req",
            "from=2026-12-01T10:00",
            "from=lte.2100-01-01T00:00:00Z",
            "to=gte.2000-01-01T00:00:00Z"
          ] do
        {:ok, view, _html} = live(conn, "/admin/debug-log?" <> qs)
        assert has_element?(view, row(error)), "expected the error entry with ?#{qs}"
        assert has_element?(view, row(info)), "expected the info entry with ?#{qs}"
      end
    end

    test "a value that cannot be used yet stays in the bar and filters nothing", %{conn: conn} do
      entry = entry_fixture()

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log?account=eq.0b3c")

      assert has_element?(view, row(entry))
      assert has_element?(view, ~s|#filter-value-form-account input[value="0b3c"]|)
    end

    test "renders the filter bar with the always-on filters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/debug-log")

      assert has_element?(view, "#debug-log-filters", "Level")
      assert has_element?(view, "#debug-log-filters", "Event")
      refute has_element?(view, ~s|#debug-log-filters button[phx-click="clear_all"]|)
    end

    test "a text filter added from the bar filters by exact match", %{conn: conn} do
      match = entry_fixture(correlation_id: "req-1")
      other = entry_fixture(correlation_id: "req-10")

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log")

      view
      |> element("#add-filter-correlation")
      |> render_hook("add_filter", %{"field" => "correlation"})

      view
      |> element("#filter-value-form-correlation")
      |> render_change(%{"filter" => %{"correlation" => "req-1"}})

      assert_patch(view, "/admin/debug-log?correlation=eq.req-1")
      assert has_element?(view, row(match))
      refute has_element?(view, row(other))
    end

    test "a filter change from the bar patches the URL", %{conn: conn} do
      match = entry_fixture(level: "error", correlation_id: "req-1")
      other = entry_fixture(level: "info", correlation_id: "req-1")

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log")

      send(
        view.pid,
        {:livefilter, :updated, %{"level" => "eq.error", "correlation" => "eq.req-1"}}
      )

      assert_patch(view, "/admin/debug-log?correlation=eq.req-1&level=eq.error")
      assert has_element?(view, row(match))
      refute has_element?(view, row(other))
      assert has_element?(view, ~s|#filter-value-form-correlation input[value="req-1"]|)
    end

    test "Clear removes the filters", %{conn: conn} do
      entry_fixture(level: "error")
      other = entry_fixture(level: "info")

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log?level=eq.error")
      refute has_element?(view, row(other))

      view |> element(~s|#debug-log-filters button[phx-click="clear_all"]|) |> render_click()

      assert_patch(view, "/admin/debug-log")
      assert has_element?(view, row(other))
    end

    test "the event filter offers registered events and the current one", %{conn: conn} do
      match = entry_fixture(event: "old.event.stop")
      other = entry_fixture(event: "my_app.a.stop")

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log?event=eq.old.event.stop")

      assert has_element?(
               view,
               ~s|#always-on-event option[value="phoenix.router_dispatch.exception"]|
             )

      assert has_element?(view, ~s|#always-on-event option[value="old.event.stop"][selected]|)
      assert has_element?(view, row(match))
      refute has_element?(view, row(other))

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log")
      refute has_element?(view, ~s|#always-on-event option[value="old.event.stop"]|)
    end

    test "Load more appends the next page and then disappears", %{conn: conn} do
      same_time = at(10)
      for _ <- 1..60, do: entry_fixture(occurred_at: same_time)

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log")
      assert row_count(view) == 50
      assert has_element?(view, "#load-more")

      view |> element("#load-more") |> render_click()

      assert row_count(view) == 60
      refute has_element?(view, "#load-more")
    end

    test "Load more keeps the filters", %{conn: conn} do
      for _ <- 1..55, do: entry_fixture(level: "error")
      for _ <- 1..5, do: entry_fixture(level: "info")

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log?level=eq.error")
      view |> element("#load-more") |> render_click()

      assert row_count(view) == 55
    end

    test "there is no Load more when everything fits on one page", %{conn: conn} do
      entry_fixture()
      {:ok, view, _html} = live(conn, ~p"/admin/debug-log")
      refute has_element?(view, "#load-more")
    end

    test "shows an empty state with no entries", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/debug-log")

      assert has_element?(view, "#debug-log-empty")
      assert has_element?(view, "#debug-log-entries")
      refute has_element?(view, "#load-more")
    end

    test "shows the capture-off notice when disabled", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/debug-log")

      assert has_element?(
               view,
               "#capture-off-notice",
               "Capture is off. Entries stored earlier are still shown."
             )
    end

    test "shows no capture-off notice when enabled", %{conn: conn} do
      original = Application.get_env(:goodbase, GoodBase.DebugLog)
      on_exit(fn -> Application.put_env(:goodbase, GoodBase.DebugLog, original) end)
      Application.put_env(:goodbase, GoodBase.DebugLog, enabled: true)

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log")
      refute has_element?(view, "#capture-off-notice")
    end
  end

  describe "show" do
    setup :register_and_log_in_superadmin

    test "uses the admin layout and keeps its back link", %{conn: conn} do
      entry = entry_fixture(event: "my_app.a.stop")

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log/#{entry.id}")

      assert has_element?(view, "#admin-title", "Debug log entry")
      assert has_element?(view, ~s|#admin-nav-debug_log[aria-current="page"]|)
      assert has_element?(view, "#admin-actions #debug-log-back")
      assert has_element?(view, "#debug-log-event-name", "my_app.a.stop")
    end

    test "renders the envelope and pretty JSON", %{conn: conn} do
      account = account_fixture(name: "Acme Corp")

      entry =
        entry_fixture(
          event: "my_app.stripe.request.stop",
          level: "warning",
          account_id: account.id,
          correlation_id: "req-1",
          occurred_at: at(14, 3, 11),
          data: %{"metadata" => %{"status" => 502}}
        )

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log/#{entry.id}")

      assert has_element?(view, "#debug-log-entry", "my_app.stripe.request.stop")
      assert has_element?(view, "#debug-log-entry", "warning")
      assert has_element?(view, "#debug-log-entry", "2026-12-01 14:03:11")
      assert has_element?(view, "#debug-log-entry", "Acme Corp")
      assert has_element?(view, "#debug-log-entry", entry.id)

      json = view |> element("#debug-log-data pre") |> render()
      assert json =~ ~s|&quot;metadata&quot;: {\n|
      assert json =~ ~s|    &quot;status&quot;: 502|
    end

    test "unknown and malformed ids are a 404", %{conn: conn} do
      assert_error_sent 404, fn -> get(conn, ~p"/admin/debug-log/#{Ecto.UUID.generate()}") end
      assert_error_sent 404, fn -> get(conn, "/admin/debug-log/nope") end
    end

    test "the correlation link filters the index", %{conn: conn} do
      entry = entry_fixture(correlation_id: "req-1")
      other = entry_fixture(correlation_id: "req-2")

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log/#{entry.id}")

      {:ok, index, _html} =
        view
        |> element(~s|#debug-log-correlation-link[href="/admin/debug-log?correlation=eq.req-1"]|)
        |> render_click()
        |> follow_redirect(conn)

      assert has_element?(index, row(entry))
      refute has_element?(index, row(other))
    end

    test "the account link filters the index", %{conn: conn} do
      account_id = Ecto.UUID.generate()
      entry = entry_fixture(account_id: account_id)

      {:ok, view, _html} = live(conn, ~p"/admin/debug-log/#{entry.id}")

      assert has_element?(
               view,
               ~s|#debug-log-account-link[href="/admin/debug-log?account=eq.#{account_id}"]|,
               account_id
             )
    end

    test "an entry with no account or correlation id shows dashes and no links", %{conn: conn} do
      entry = entry_fixture()
      {:ok, view, _html} = live(conn, ~p"/admin/debug-log/#{entry.id}")

      refute has_element?(view, "#debug-log-account-link")
      refute has_element?(view, "#debug-log-correlation-link")
    end
  end
end
