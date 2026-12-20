defmodule GoodBaseWeb.Admin.ComponentsLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  test "non-superadmins get a 404", %{conn: conn} do
    %{conn: conn} = register_and_log_in_user(%{conn: conn})
    assert_error_sent 404, fn -> get(conn, ~p"/admin/components") end
  end

  describe "page" do
    setup :register_and_log_in_superadmin

    # The switch and combobox submit through hidden inputs, so a form gets
    # their values with no client-side code.
    test "the form switch and comboboxes submit their values", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/components")

      view |> form("#kit-form") |> render_submit()

      submitted = view |> element("#kit-form-submitted") |> render()
      assert submitted =~ ~s(&quot;digest&quot; =&gt; &quot;true&quot;)
      assert submitted =~ ~s(&quot;time_zone&quot; =&gt; &quot;UTC&quot;)
      assert submitted =~ ~s(&quot;labels&quot; =&gt; [&quot;&quot;, &quot;docs&quot;])
      assert submitted =~ ~s(&quot;plan&quot; =&gt; &quot;pro&quot;)
      assert submitted =~ ~s(&quot;scopes&quot; =&gt; [&quot;&quot;, &quot;api:read&quot;])
    end

    test "load more adds timeline events until there are none left", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/components")

      assert view |> element("#kit-timeline") |> render() |> String.split("<li") |> length() == 4

      view |> element("#kit-load-more") |> render_click()

      assert view |> element("#kit-timeline") |> render() =~ "Account created"
      refute has_element?(view, "#kit-load-more")
    end

    test "a sortable header patches the order into the URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/components")

      assert has_element?(view, "#kit-table th[aria-sort=ascending]", "Name")
      view |> element("#kit-table th a", "Joined") |> render_click()
      assert_patch(view, "/admin/components?sort=joined.asc")
      assert has_element?(view, "#kit-table th[aria-sort=ascending]", "Joined")
      assert has_element?(view, "#kit-table th[aria-sort=none]", "Name")

      ids =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#kit-sortable tr")
        |> LazyHTML.attribute("id")

      assert ids == ["kit-row-ada", "kit-row-grace", "kit-row-alan"]

      {:ok, view, _html} = live(conn, ~p"/admin/components?sort=bogus")
      assert has_element?(view, "#kit-table th[aria-sort=ascending]", "Name")
    end

    test "the saved views controls toggle and move columns and open their dialogs", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/components")

      view |> element("#kit-columns-toggle-confirmed") |> render_click()

      assert view |> element("#kit-column-readout") |> render() =~
               "email, roles, joined, confirmed"

      view |> element("#kit-columns-up-confirmed") |> render_click()

      assert view |> element("#kit-column-readout") |> render() =~
               "email, roles, confirmed, joined"

      assert view |> element("#kit-columns-announcement") |> render() =~
               "Confirmed moved to position 3 of 4."

      # The required column can't be toggled off, even by a forged event.
      render_click(view, "toggle_column", %{"column" => "email"})
      assert view |> element("#kit-column-readout") |> render() =~ "email, roles"

      view |> element("#kit-view-bar-save-as") |> render_click()
      assert has_element?(view, "#kit-save-view #kit-save-view-owner-account")
      view |> element("#kit-save-view-cancel") |> render_click()
      refute has_element?(view, "#kit-save-view")

      view |> element("#kit-manage-views-delete-kit-view-open") |> render_click()
      assert has_element?(view, "#kit-delete-view", "Open invites")
      view |> element("#kit-delete-view-confirm") |> render_click()
      refute has_element?(view, "#kit-delete-view")
    end

    test "a sheet opens on its side and closes", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/components")

      view |> element("#kit-open-sheet-bottom") |> render_click()
      assert has_element?(view, "#kit-sheet.ui-sheet-bottom[role=dialog]")

      render_keydown(view, "close_sheet", %{"key" => "Escape"})
      refute has_element?(view, "#kit-sheet")
    end

    test "assistant turn, runs, meter, streaming composer, and approval cards work interactively",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/components")

      assert has_element?(view, "#kit-meter-ok-trigger")
      assert has_element?(view, "#kit-agent-plan")
      assert has_element?(view, "#kit-runs")
      assert has_element?(view, "#kit-reasoning-done")
      assert has_element?(view, "#kit-cite-1-trigger")
      assert has_element?(view, "p span#kit-cite-1[popover=auto]")

      view |> element("#kit-rate-up") |> render_click()
      assert has_element?(view, "#kit-rate-up[aria-pressed=true]")

      view |> element("#kit-toggle-streaming") |> render_click()
      assert has_element?(view, "#kit-composer[data-streaming=true]")
      assert has_element?(view, "button[data-composer-stop]")
      view |> element("button[data-composer-stop]") |> render_click()
      assert has_element?(view, "#kit-composer[data-streaming=false]")

      view |> element("#kit-approval-tool-approve") |> render_click()
      assert has_element?(view, "#kit-approval-tool .status-badge-primary", "Approved")

      view
      |> form("#kit-approval-questions-form", %{"target" => "production"})
      |> render_change()

      assert has_element?(
               view,
               "#kit-approval-questions-form input[type=radio][value=production][checked]"
             )

      view |> form("#kit-approval-questions-form", %{"target" => "production"}) |> render_submit()
      assert has_element?(view, "#kit-approval-questions .status-badge-primary", "Answered")

      view |> form("#kit-secret-card-form", %{"secret" => "whsec_test"}) |> render_submit()
      assert has_element?(view, "#kit-secret-card .status-badge-primary", "Provided")
      refute has_element?(view, "#kit-secret-card-input")
      refute render(view) =~ "whsec_test"
    end
  end
end
