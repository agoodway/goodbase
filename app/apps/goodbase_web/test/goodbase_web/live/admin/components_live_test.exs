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

    test "a sheet opens on its side and closes", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/components")

      view |> element("#kit-open-sheet-bottom") |> render_click()
      assert has_element?(view, "#kit-sheet.ui-sheet-bottom[role=dialog]")

      render_keydown(view, "close_sheet", %{"key" => "Escape"})
      refute has_element?(view, "#kit-sheet")
    end
  end
end
