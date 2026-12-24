defmodule GoodBaseWeb.LayoutsAdminTest do
  # Not async: some tests change the :admin_nav application env.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.Scope
  alias GoodBaseWeb.Layouts

  setup do
    original = Application.fetch_env(:goodbase_web, :admin_nav)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:goodbase_web, :admin_nav, value)
        :error -> Application.delete_env(:goodbase_web, :admin_nav)
      end
    end)

    %{scope: Scope.for_user(superadmin_fixture())}
  end

  defp render_admin(assigns) do
    assigns = Map.put_new(assigns, :active, nil)

    ~H"""
    <Layouts.admin flash={%{}} current_scope={@scope} title="Debug log" active={@active}>
      body-text
    </Layouts.admin>
    """
    |> rendered_to_string()
    |> LazyHTML.from_fragment()
  end

  defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()

  defp attr_of(html, selector, name),
    do: html |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  test "renders the title, the content and the flash group", %{scope: scope} do
    html = render_admin(%{scope: scope})

    assert html |> LazyHTML.query("#admin-title") |> LazyHTML.text() =~ "Debug log"
    assert LazyHTML.text(html) =~ "body-text"
    assert count(html, "#flash-group") == 1
  end

  test "renders the actions slot beside the title", %{scope: scope} do
    assigns = %{scope: scope}

    html =
      ~H"""
      <Layouts.admin flash={%{}} current_scope={@scope} title="Debug log">
        <:actions><a id="an-action">x</a></:actions>
        body-text
      </Layouts.admin>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert count(html, "#admin-actions #an-action") == 1
  end

  test "omits the actions container when there are no actions", %{scope: scope} do
    assert count(render_admin(%{scope: scope}), "#admin-actions") == 0
  end

  test "renders dropdown groups and direct links for desktop and mobile", %{scope: scope} do
    html = render_admin(%{scope: scope})

    assert count(html, "#admin-nav-group-system-trigger") == 1
    assert count(html, "#admin-nav-group-configuration-trigger") == 1
    assert attr_of(html, "#admin-nav-debug_log", "href") == ["/admin/debug-log"]
    assert attr_of(html, "#admin-nav-users", "href") == ["/admin/users"]
    assert attr_of(html, "#admin-mobile-nav-debug_log", "href") == ["/admin/debug-log"]
    assert html |> LazyHTML.query("#admin-nav-debug_log") |> LazyHTML.text() =~ "Debug log"

    assert html |> LazyHTML.query("#admin-mobile-nav-group-system") |> LazyHTML.text() =~
             "// System"
  end

  test "marks the active group trigger and active item as current page", %{scope: scope} do
    html = render_admin(%{scope: scope, active: :workflows})

    assert count(html, ~s|#admin-nav-workflows[aria-current="page"]|) == 1
    assert count(html, ~s|#admin-mobile-nav-workflows[aria-current="page"]|) == 1
    assert [sys_classes] = attr_of(html, "#admin-nav-group-system-trigger", "class")
    assert "active" in String.split(sys_classes)
    assert [cfg_classes] = attr_of(html, "#admin-nav-group-configuration-trigger", "class")
    refute "active" in String.split(cfg_classes)
    assert count(html, "#admin-nav-debug_log[aria-current]") == 0
  end

  test "marks only the active flat item as the current page", %{scope: scope} do
    Application.put_env(:goodbase_web, :admin_nav,
      debug_log: [label: "Debug log", path: "/admin/debug-log"],
      billing: [label: "Billing", path: "/admin/billing"]
    )

    html = render_admin(%{scope: scope, active: :billing})

    assert count(html, ~s|#admin-nav-billing[aria-current="page"]|) == 1
    assert count(html, ~s|#admin-mobile-nav-billing[aria-current="page"]|) == 1
    assert count(html, "#admin-nav-debug_log[aria-current]") == 0
    assert count(html, "#admin-mobile-nav-debug_log[aria-current]") == 0
  end

  test "an unknown active key marks nothing", %{scope: scope} do
    html = render_admin(%{scope: scope, active: :nope})

    assert count(html, "#admin-nav-debug_log") == 1
    assert count(html, "[aria-current]") == 0
  end

  test "renders with no links when admin_nav is empty or unset", %{scope: scope} do
    Application.put_env(:goodbase_web, :admin_nav, [])
    assert count(render_admin(%{scope: scope}), ~s|a[id^="admin-nav-"]|) == 0

    Application.delete_env(:goodbase_web, :admin_nav)
    html = render_admin(%{scope: scope})
    assert count(html, ~s|a[id^="admin-nav-"]|) == 0
    assert count(html, "#admin-title") == 1
  end

  test "skips nav entries and empty groups that are switched off or malformed", %{scope: scope} do
    Application.put_env(:goodbase_web, :admin_nav,
      debug_log: false,
      broken: "/admin/broken",
      no_path: [label: "No path"],
      emptied: [label: "Emptied", items: [only: false]],
      group: [
        label: "Group",
        items: [
          disabled: false,
          valid: [label: "Valid", path: "/admin/valid"]
        ]
      ],
      billing: [label: "Billing", path: "/admin/billing"]
    )

    html = render_admin(%{scope: scope})

    assert count(html, "#admin-nav-group-emptied-trigger") == 0
    assert count(html, "#admin-nav-group-group-trigger") == 1

    assert attr_of(html, ~s|a[id^="admin-nav-"]|, "id") == [
             "admin-nav-valid",
             "admin-nav-billing"
           ]

    assert attr_of(html, ~s|a[id^="admin-mobile-nav-"]|, "id") == [
             "admin-mobile-nav-valid",
             "admin-mobile-nav-billing"
           ]
  end

  test "renders with no links when admin_nav is not a keyword list", %{scope: scope} do
    Application.put_env(:goodbase_web, :admin_nav, %{billing: [label: "B", path: "/b"]})

    html = render_admin(%{scope: scope})

    assert count(html, ~s|a[id^="admin-nav-"]|) == 0
    assert count(html, "#admin-title") == 1
  end

  test "shows the user's email and avatar initial in the user menu" do
    email = "a-very-long-address-for-testing@example.com"
    html = render_admin(%{scope: Scope.for_user(superadmin_fixture(email: email))})

    assert html
           |> LazyHTML.query("#admin-user-menu .ui-avatar")
           |> LazyHTML.text()
           |> String.trim() ==
             "A"

    assert html |> LazyHTML.query("#admin-user-menu") |> LazyHTML.text() =~ email
  end

  test "links back to the app inside the user dropdown, plus settings and sign out",
       %{scope: scope} do
    html = render_admin(%{scope: scope})

    assert attr_of(html, "#admin-user-menu #admin-back-to-app", "href") == ["/dashboard"]
    assert count(html, ~s|#admin-user-menu a[href="/users/settings"]|) == 1
    assert count(html, ~s|#admin-user-menu a[href="/users/log-out"][data-method="delete"]|) == 1
    assert count(html, ~s|#admin-mobile-menu a[href="/users/log-out"][data-method="delete"]|) == 1
  end

  test "the mobile menu starts hidden and has a toggle button", %{scope: scope} do
    html = render_admin(%{scope: scope})

    assert [classes] = attr_of(html, "#admin-mobile-menu", "class")
    assert "hidden" in String.split(classes)
    assert count(html, "#admin-mobile-menu-button[phx-click]") == 1
  end

  test "the admin link follows the first admin_nav item, and hides without one",
       %{conn: conn} do
    original = Application.fetch_env!(:goodbase_web, :admin_nav)
    %{conn: conn, user: user} = register_and_log_in_superadmin(%{conn: conn})
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    path = ~p"/dashboard/accounts/#{account.slug}"

    without_debug_log = put_in(original, [:system, :items, :debug_log], false)

    Application.put_env(:goodbase_web, :admin_nav, without_debug_log)
    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, "#dashboard-admin-link[href='/admin/workflows']")

    root = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()

    assert root |> LazyHTML.query(~s|#admin-link[href="/admin/workflows"]|) |> Enum.count() == 1

    Application.put_env(:goodbase_web, :admin_nav, Keyword.put(original, :system, false))
    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, "#dashboard-admin-link[href='/admin/feature-flags']")

    Application.put_env(
      :goodbase_web,
      :admin_nav,
      Enum.map(original, fn {k, _} -> {k, false} end)
    )

    {:ok, view, _html} = live(conn, path)
    refute has_element?(view, "#dashboard-admin-link")
  end
end
