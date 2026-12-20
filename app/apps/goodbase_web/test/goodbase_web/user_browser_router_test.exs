defmodule GoodBaseWeb.UserBrowserRouterTest do
  # Not async: the router and the nav are application config, which is global.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest
  alias GoodBase.Notifications.{DeliverJob, Notification}

  setup do
    restore =
      for key <- [
            :browser_router,
            :browser_plugs,
            :root_body,
            :account_on_mount,
            :dashboard_layout,
            :dashboard_layouts,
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

  defmodule ProductLayouts do
    use GoodBaseWeb, :html
    alias GoodBaseWeb.Dashboard

    def workspace(assigns) do
      ~H"""
      <Dashboard.shell context={@dashboard}>
        <Dashboard.navigation context={@dashboard} orientation={:horizontal} id="tabs" />
        <Dashboard.header_actions context={@dashboard} />
        <main id="main" tabindex="-1" class="workspace">{@inner_content}</main>
      </Dashboard.shell>
      """
    end

    def editor(assigns) do
      ~H"""
      <Dashboard.shell context={@dashboard}>
        <:messages :let={flash}>
          <div id="feedback">{flash["info"]}</div>
        </:messages>
        <output id="badge">{@dashboard.unread_count}</output>
        <main id="main" tabindex="-1" class="editor">{@inner_content}</main>
      </Dashboard.shell>
      """
    end
  end

  describe "named dashboard layouts" do
    setup do
      Application.put_env(:goodbase_web, :dashboard_layouts,
        workspace: {ProductLayouts, :workspace},
        editor: {ProductLayouts, :editor}
      )

      Application.put_env(:goodbase_web, :dashboard_layout, :workspace)
    end

    test "core and product pages inherit the default and respect explicit overrides", c do
      conn = log_in_user(c.conn, c.user)

      for path <- ["/dashboard/accounts/#{c.account.slug}", widgets_path(c.account)] do
        {:ok, view, _} = live(conn, path)
        assert has_element?(view, "main.workspace")
        assert has_element?(view, "#tabs-widgets")
        refute has_element?(view, "#tabs-account-roles")
        assert has_element?(view, "#notification-bell")
        assert has_element?(view, "#client-error")
        refute has_element?(view, "#sidebar")
      end

      {:ok, view, _} = live(conn, widgets_path(c.account) <> "/stock")
      assert has_element?(view, "#sidebar-widgets")
      refute has_element?(view, "main.workspace")
    end

    test "custom feedback receives the flash once alongside connection notices", c do
      conn =
        c.conn |> log_in_user(c.user) |> put_session("phoenix_flash", %{"info" => "Draft saved"})

      {:ok, view, _} = live(conn, widgets_path(c.account) <> "/edit")
      assert has_element?(view, "#feedback", "Draft saved")
      refute has_element?(view, "#flash-info")
      assert has_element?(view, "#server-error")
    end

    test "editor receives notification delivery without a bell", c do
      {:ok, view, _} = c.conn |> log_in_user(c.user) |> live(widgets_path(c.account) <> "/edit")

      assert has_element?(
               view,
               "#dashboard-layout[data-palette-account='#{c.account.slug}'] main.editor #widgets-account"
             )

      refute has_element?(view, "#notification-bell")
      assert has_element?(view, "#badge", "0")
      {:ok, 1} = GoodBase.Notifications.notify(c.account.id, "fixture:ping", [c.user.id])
      [notice] = GoodBase.Repo.all(Notification)
      DeliverJob.run(%{"ids" => [notice.id]})
      assert has_element?(view, "#badge", "1")
    end

    test "the warning and exit remain available in a headerless editor", c do
      member = user_fixture()
      account_user_fixture(member, c.account, :member)

      conn =
        c.conn
        |> log_in_user(c.user)
        |> post("/dashboard/accounts/#{c.account.slug}/impersonation", %{"user_id" => member.id})
        |> recycle()

      for suffix <- ["", "/edit"] do
        {:ok, view, _} = live(conn, widgets_path(c.account) <> suffix)
        html = render(view)

        assert :binary.match(html, "id=\"stop-impersonating\"") <
                 :binary.match(html, "id=\"main\"")

        assert has_element?(view, "#impersonation-target", member.email)
        assert has_element?(view, "#stop-impersonating[data-method=delete]")

        assert Enum.count(
                 LazyHTML.query(LazyHTML.from_fragment(render(view)), "#impersonation-chip")
               ) ==
                 1
      end
    end

    test "repeated inherited and named scopes retain their layout", c do
      conn = log_in_user(c.conn, c.user)

      for {suffix, layout} <- [{"/more", "workspace"}, {"/another-editor", "editor"}] do
        {:ok, view, _} = live(conn, widgets_path(c.account) <> suffix)
        assert has_element?(view, "main.#{layout}")
      end
    end

    test "invalid layout declarations fail at router compilation" do
      for opts <- [[layout: false], [layout: true], [layout: "editor"], [unknown: :editor]] do
        assert_raise ArgumentError, fn ->
          Code.compile_quoted(
            quote do
              defmodule InvalidDashboardRouter do
                use GoodBaseWeb.BrowserRouter

                account_scope UserAppWeb, unquote(opts) do
                  live "/widgets", WidgetsLive, :index
                end
              end
            end
          )
        end
      end
    end

    test "boot defers unavailable downstream modules and rejects missing exports" do
      Application.put_env(:goodbase_web, :dashboard_layouts,
        workspace: {DownstreamWeb.Layouts, :workspace}
      )

      assert :ok = GoodBaseWeb.Dashboard.validate_config!()
      assert_raise ArgumentError, ~r/cannot load/, fn -> GoodBaseWeb.Dashboard.resolve!(nil) end

      Application.put_env(:goodbase_web, :dashboard_layouts,
        workspace: {ProductLayouts, :missing}
      )

      assert_raise ArgumentError, ~r/missing/, fn -> GoodBaseWeb.Dashboard.validate_config!() end
    end

    test "disabled entries cannot be selected or used as the default" do
      Application.put_env(:goodbase_web, :dashboard_layouts,
        workspace: {ProductLayouts, :workspace},
        editor: false
      )

      assert :ok = GoodBaseWeb.Dashboard.validate_config!()
      assert_raise ArgumentError, ~r/editor/, fn -> GoodBaseWeb.Dashboard.resolve!(:editor) end
      Application.put_env(:goodbase_web, :dashboard_layout, :editor)
      assert_raise ArgumentError, ~r/editor/, fn -> GoodBaseWeb.Dashboard.validate_config!() end
    end

    test "misconfigured names and missing exports fail with the offending key" do
      assert_raise ArgumentError, ~r/unknown dashboard layout :missing/, fn ->
        GoodBaseWeb.Dashboard.resolve!(:missing)
      end

      for entries <- [
            [default: {ProductLayouts, :editor}],
            [workspace: {ProductLayouts, :workspace}, editor: {ProductLayouts, :missing}],
            [editor: {ProductLayouts, :editor}, editor: {ProductLayouts, :editor}]
          ] do
        Application.put_env(:goodbase_web, :dashboard_layouts, entries)

        assert_raise ArgumentError, ~r/default|editor/, fn ->
          GoodBaseWeb.Dashboard.validate_config!()
        end
      end
    end
  end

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
      owner = user_fixture()
      account_user_fixture(owner, c.account, :owner)
      {:ok, view, _html} = c.conn |> log_in_user(owner) |> live(widgets_path(c.account))

      assert has_element?(view, "#sidebar-account-users")
      assert has_element?(view, "#sidebar-service-accounts")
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
        Keyword.merge(
          Keyword.take(Application.fetch_env!(:goodbase_web, :user_menu), [
            :settings,
            :notification_settings
          ]),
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
