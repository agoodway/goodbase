defmodule GoodBaseWeb.UserBrowserRouterTest do
  # Not async: the router and the nav are application config, which is global.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  setup do
    restore =
      for key <- [
            :browser_router,
            :browser_plugs,
            :root_body,
            :account_on_mount,
            :dashboard_nav,
            :admin_nav,
            :dashboard_top_bar,
            :user_menu
          ],
          do: {key, Application.fetch_env(:goodbase_web, key)}

    on_exit(fn ->
      for {key, previous} <- restore do
        case previous do
          {:ok, value} -> Application.put_env(:goodbase_web, key, value)
          :error -> Application.delete_env(:goodbase_web, key)
        end
      end
    end)

    Application.put_env(:goodbase_web, :browser_router, UserAppWeb.Router)

    # As a user app's config would: merged into the defaults by key.
    Application.put_env(
      :goodbase_web,
      :dashboard_nav,
      Config.Reader.merge(
        [goodbase_web: [dashboard_nav: Application.fetch_env!(:goodbase_web, :dashboard_nav)]],
        goodbase_web: [
          dashboard_nav: [
            account: [
              items: [
                account_roles: false,
                widgets: [
                  label: "Widgets",
                  icon: "hero-cube",
                  path: "/dashboard/accounts/:account_slug/widgets"
                ]
              ]
            ],
            overview: false
          ]
        ]
      )[:goodbase_web][:dashboard_nav]
    )

    Application.put_env(
      :goodbase_web,
      :admin_nav,
      Keyword.put(Application.fetch_env!(:goodbase_web, :admin_nav), :billing,
        label: "Billing",
        path: "/admin/billing"
      )
    )

    account = account_fixture()
    user = user_fixture()
    account_user_fixture(user, account, :admin)
    %{account: account, user: user}
  end

  defp widgets_path(account), do: "/dashboard/accounts/#{account.slug}/widgets"

  describe "an account page in the user router" do
    test "renders for a member in the dashboard layout, with its sidebar item active", c do
      {:ok, view, _html} = c.conn |> log_in_user(c.user) |> live(widgets_path(c.account))

      assert view |> element("#widgets-account") |> render() =~ c.account.slug
      assert has_element?(view, "#dashboard-layout")

      assert has_element?(
               view,
               ~s|#sidebar-widgets[aria-current="page"][href="#{widgets_path(c.account)}"]|
             )
    end

    test "the sidebar keeps the defaults the user app did not switch off", c do
      {:ok, view, _html} = c.conn |> log_in_user(c.user) |> live(widgets_path(c.account))

      assert has_element?(view, "#sidebar-account-users")
      assert has_element?(view, "#sidebar-api-keys")
      assert has_element?(view, "#sidebar-settings")
      refute has_element?(view, "#sidebar-account-roles")
      refute has_element?(view, "#sidebar-section-overview")
      refute has_element?(view, "#sidebar-dashboard")
    end

    test "sends a non-member to /dashboard", c do
      conn = c.conn |> log_in_user(user_fixture()) |> get(widgets_path(c.account))

      assert redirected_to(conn) == "/dashboard"
    end

    test "sends a signed-out visitor to log in", c do
      assert redirected_to(get(c.conn, widgets_path(c.account))) == "/users/log-in"
    end
  end

  describe "an admin page in the user router" do
    test "renders for a superadmin with its admin nav item active", c do
      {:ok, view, _html} = c.conn |> log_in_user(superadmin_fixture()) |> live("/admin/billing")

      assert has_element?(view, "#billing-page")
      assert has_element?(view, ~s|#admin-nav-billing[aria-current="page"]|)
    end

    test "is a 404 for a signed-in user who is not a superadmin", c do
      conn = log_in_user(c.conn, c.user)

      assert_error_sent 404, fn -> get(conn, "/admin/billing") end
    end
  end

  describe "the account menu" do
    test "adds the user app's items after the defaults, by permission", c do
      Application.put_env(
        :goodbase_web,
        :user_menu,
        Keyword.merge(Application.fetch_env!(:goodbase_web, :user_menu),
          settings: false,
          billing: [
            label: "Billing",
            icon: "hero-credit-card-mini",
            path: "/dashboard/accounts/:account_slug/billing",
            permission: "members:view"
          ],
          # Admin only; the member below lacks it.
          danger: [
            label: "Danger",
            icon: "hero-fire-mini",
            path: "/danger",
            permission: "members:invite"
          ]
        )
      )

      member = user_fixture()
      account_user_fixture(member, c.account, :member)
      {:ok, view, _html} = c.conn |> log_in_user(member) |> live(widgets_path(c.account))

      billing = "/dashboard/accounts/#{c.account.slug}/billing"
      assert has_element?(view, ~s|#dashboard-billing-link[href="#{billing}"]|, "Billing")
      assert has_element?(view, "#dashboard-notification-settings-link")
      refute has_element?(view, "#dashboard-settings-link")
      refute has_element?(view, "#dashboard-danger-link")

      ids =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s|a.menu-item[id^="dashboard-"]|)
        |> LazyHTML.attribute("id")

      assert ids == ["dashboard-notification-settings-link", "dashboard-billing-link"]
    end
  end

  describe "top bar widgets" do
    test "render in config order, left of the bell, with the current account", c do
      Application.put_env(:goodbase_web, :dashboard_top_bar,
        empty: {UserAppWeb.TopBar, :nothing},
        plan_badge: {UserAppWeb.TopBar, :plan_badge},
        missing: {UserAppWeb.TopBar, :no_such_function},
        removed: false
      )

      {:ok, view, _html} = c.conn |> log_in_user(c.user) |> live(widgets_path(c.account))

      assert view |> element("header #top-bar-widget-plan-badge #plan-badge") |> render() =~
               "Pro · #{c.account.slug}"

      assert has_element?(view, "#top-bar-widget-empty")
      refute has_element?(view, "#top-bar-widget-missing")
      refute has_element?(view, "#top-bar-widget-removed")

      html = render(view)

      {badge, _} = :binary.match(html, "top-bar-widget-plan-badge")
      {bell, _} = :binary.match(html, "notification-bell")
      assert badge < bell
    end
  end

  test "upstream routes still win", c do
    {:ok, view, _html} =
      c.conn |> log_in_user(c.user) |> live("/dashboard/accounts/#{c.account.slug}")

    assert has_element?(view, "#dashboard")
  end

  test "a user route outside /dashboard and /admin is never reached", c do
    assert c.conn |> log_in_user(c.user) |> get("/elsewhere/widgets") |> Map.get(:status) == 404
  end

  test "without a user router, an unknown path is a 404", c do
    Application.delete_env(:goodbase_web, :browser_router)

    assert get(c.conn, widgets_path(c.account)).status == 404
  end

  describe "keyword-list :browser_router" do
    test "dispatches across multiple routers and skips false entries", c do
      Application.put_env(:goodbase_web, :browser_router,
        disabled: false,
        user: UserAppWeb.Router,
        extra: UserAppWeb.ExtraRouter
      )

      superadmin = superadmin_fixture()
      {:ok, view1, _html} = c.conn |> log_in_user(superadmin) |> live("/admin/billing")
      assert has_element?(view1, "#billing-page")

      {:ok, view2, _html} = c.conn |> log_in_user(superadmin) |> live("/admin/extra-billing")
      assert has_element?(view2, "#billing-page")

      assert c.conn |> log_in_user(superadmin) |> get("/admin/does-not-exist") |> Map.get(:status) ==
               404
    end
  end

  describe ":account_on_mount" do
    test "hooks run in config order after the account is loaded", c do
      Application.put_env(:goodbase_web, :account_on_mount,
        first: {UserAppWeb.AccountHook, :first},
        removed: false,
        second: {UserAppWeb.AccountHook, :second}
      )

      {:ok, view, _html} = c.conn |> log_in_user(c.user) |> live(widgets_path(c.account))

      assert view |> element("#widgets-hooked") |> render() =~
               "first:#{c.account.slug},second:#{c.account.slug}"
    end

    test "hooks run on upstream account pages too, and a halt stops the page", c do
      Application.put_env(:goodbase_web, :account_on_mount, gate: {UserAppWeb.AccountHook, :halt})

      assert {:error, {:redirect, %{to: "/"}}} =
               c.conn |> log_in_user(c.user) |> live("/dashboard/accounts/#{c.account.slug}")
    end
  end

  describe ":browser_plugs" do
    test "runs configured plugs in order and skips false entries", c do
      Application.put_env(:goodbase_web, :browser_plugs,
        off: false,
        tag: {UserAppWeb.TagPlug, [val: "ran"]}
      )

      conn = get(c.conn, "/")
      assert Plug.Conn.get_resp_header(conn, "x-browser-plug") == ["ran"]
    end

    test "stops when a plug halts the connection", c do
      Application.put_env(:goodbase_web, :browser_plugs,
        stopper: UserAppWeb.HaltPlug,
        tag: {UserAppWeb.TagPlug, [val: "after-halt"]}
      )

      conn = get(c.conn, "/")
      assert conn.status == 418
      assert Plug.Conn.get_resp_header(conn, "x-browser-plug") == []
    end
  end

  describe ":root_body" do
    test "renders configured components before </body> on public and LiveView pages", c do
      Application.put_env(:goodbase_web, :root_body,
        disabled: false,
        missing: {UserAppWeb.TopBar, :does_not_exist},
        marker: {UserAppWeb.TopBar, :root_body_marker}
      )

      anon_html = c.conn |> get("/") |> html_response(200)
      assert anon_html =~ ~s|id="root-body-marker"|
      assert anon_html =~ ~s|data-path="/"|
      assert anon_html =~ "anon"

      {:ok, _view, lv_html} = c.conn |> log_in_user(c.user) |> live(widgets_path(c.account))
      assert lv_html =~ ~s|id="root-body-marker"|
      assert lv_html =~ c.user.email
    end
  end
end
