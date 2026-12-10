defmodule GoodBase.IssuesWeb.Admin.ErrorsLiveTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Issues
  alias GoodBase.Issues.{Event, LocalWriter}

  defp seed_error(attrs) do
    attrs = Map.new(attrs)

    fingerprint =
      Map.get_lazy(attrs, :fingerprint, fn ->
        :crypto.hash(:sha256, Ecto.UUID.generate()) |> Base.encode16(case: :lower)
      end)

    event = %Event{
      source: Map.get(attrs, :source, "server"),
      kind: Map.get(attrs, :kind, "RuntimeError"),
      reason: Map.get(attrs, :reason, "something went wrong"),
      source_function: Map.get(attrs, :source_function, "MyApp.Jobs.run/1"),
      source_line: Map.get(attrs, :source_line, "lib/my_app/jobs.ex:19"),
      fingerprint: fingerprint,
      stacktrace: %{
        lines: [
          %{
            application: "goodbase",
            module: "MyApp.Jobs",
            function: "run",
            arity: 1,
            file: "lib/my_app/jobs.ex",
            line: 19
          }
        ]
      },
      context: %{"route" => "/checkout"},
      breadcrumbs: ["clicked pay"],
      correlation_id: Map.get(attrs, :correlation_id, "corr-abc-1"),
      occurred_at: Map.get(attrs, :occurred_at, DateTime.utc_now())
    }

    {:ok, {error, occ}} = LocalWriter.record_sync(event)
    {error, occ}
  end

  describe "authorization" do
    test "redirects guests to log in", %{conn: conn} do
      assert redirected_to(get(conn, "/admin/errors")) == "/users/log-in"
    end

    test "returns 404 to non-superadmin signed-in users", %{conn: conn} do
      user = user_fixture()
      authed = log_in_user(conn, user)

      assert_error_sent 404, fn -> get(authed, "/admin/errors") end
    end
  end

  describe "/admin/errors index" do
    test "lists errors, filters by status and source, and toggles status inline", %{conn: conn} do
      {server_err, _} = seed_error(kind: "RuntimeError", source: "server", reason: "boom 500")

      {browser_err, _} =
        seed_error(kind: "javascript_uncaught", source: "browser", reason: "js boom")

      superadmin = superadmin_fixture()
      {:ok, view, _html} = conn |> log_in_user(superadmin) |> live("/admin/errors")

      assert has_element?(view, "#admin-nav-errors[aria-current=\"page\"]")
      assert has_element?(view, "#error-#{server_err.id}")
      assert has_element?(view, "#error-#{browser_err.id}")
      assert has_element?(view, "#cloud-status-badge", "Local only")

      # Filter to browser only via URL query string.
      {:ok, filtered, _html} =
        conn |> log_in_user(superadmin) |> live("/admin/errors?source=eq.browser")

      refute has_element?(filtered, "#error-#{server_err.id}")
      assert has_element?(filtered, "#error-#{browser_err.id}")

      # Resolve inline.
      filtered |> element("#toggle-status-#{browser_err.id}") |> render_click()
      assert {:ok, updated} = Issues.get_error(browser_err.id)
      assert updated.status == "resolved"
    end
  end

  describe "/admin/errors/:id show" do
    test "displays stacktrace, debug-log correlation link, toggles status/mute, and deletes", %{
      conn: conn
    } do
      {error, _occ1} = seed_error(correlation_id: "corr-xyz-99", reason: "first failure")
      error_id = error.id

      {:ok, {%{id: ^error_id}, occ2}} =
        LocalWriter.record_sync(%Event{
          source: "server",
          kind: error.kind,
          reason: "second failure",
          source_function: error.source_function,
          source_line: error.source_line,
          fingerprint: error.fingerprint,
          stacktrace: %{lines: []},
          context: %{"attempt" => 2},
          correlation_id: "corr-xyz-100",
          occurred_at: DateTime.add(DateTime.utc_now(), 1, :second)
        })

      superadmin = superadmin_fixture()
      {:ok, view, _html} = conn |> log_in_user(superadmin) |> live("/admin/errors/#{error.id}")

      assert has_element?(view, "#issues-error-reason", "second failure")
      assert has_element?(view, "#issues-occurrence-picker")
      assert has_element?(view, "#select-occ-#{occ2.id}")

      assert has_element?(
               view,
               ~s|#issues-debug-log-link[href="/admin/debug-log?correlation=eq.corr-xyz-100"]|
             )

      # Resolve and mute.
      view |> element("#issues-error-toggle-status") |> render_click()
      assert {:ok, %{status: "resolved"}} = Issues.get_error(error.id)

      view |> element("#issues-error-toggle-mute") |> render_click()
      assert {:ok, %{muted: true}} = Issues.get_error(error.id)

      # Delete via confirm dialog.
      view |> element("#issues-error-delete") |> render_click()
      assert has_element?(view, "#delete-error-dialog")

      {:ok, _index_view, _html} =
        view
        |> element("#delete-error-dialog-confirm")
        |> render_click()
        |> follow_redirect(conn |> log_in_user(superadmin), "/admin/errors")

      assert {:error, :not_found} = Issues.get_error(error.id)
    end

    test "returns 404 for unknown or malformed error ID", %{conn: conn} do
      superadmin = superadmin_fixture()
      authed = log_in_user(conn, superadmin)

      assert_error_sent 404, fn -> get(authed, "/admin/errors/not-a-uuid") end
      assert_error_sent 404, fn -> get(authed, "/admin/errors/#{Ecto.UUID.generate()}") end
    end
  end
end
