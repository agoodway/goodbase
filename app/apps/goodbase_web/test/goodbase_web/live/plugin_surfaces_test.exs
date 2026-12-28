defmodule GoodBaseWeb.PluginSurfacesTest do
  use GoodBaseWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import GoodBase.AccountsFixtures
  alias GoodBase.{Accounts, AuthorizationFixtures}
  alias GoodBase.Plugins.Reconciler
  alias GoodBaseWeb.PluginHost

  defmodule Fixture do
    def start(account, pid) do
      field = %{key: "points", label: "Points", type: :integer, min: 1, max: 99, default: 9}

      page = %{
        plugin_id: "acme.loyalty",
        key: "points",
        title: "Points",
        generation: 7,
        read: "balance",
        actions: [%{label: "Adjust", operation: "adjust", fields: [field]}],
        menu: [
          %{slot: :dashboard, label: "Points <earned>", key: "points", order: 2},
          %{slot: :user_menu, label: "My points", key: "mine", order: 1}
        ]
      }

      plugin = %{
        id: page.plugin_id,
        name: "Loyalty",
        version: "1.0",
        enabled: false,
        manage: true,
        ready: true,
        revision: 0,
        generation: nil,
        fields: [field],
        capabilities: ["award"],
        settings_version: 1,
        contract_id: "v1",
        secrets: [
          %{
            key: "credential",
            label: "Credential",
            present: true,
            required: false,
            choices: [{"Approved credential", "SENTINEL"}]
          }
        ],
        pending: true,
        health: "Ready",
        permissions: ["view"],
        operations: ["balance"],
        hooks: ["order.completed"],
        workers: ["sync pending"],
        rules: ["award stale"],
        blockers: [],
        deliveries: 0,
        last_failure: nil,
        failed_at: nil
      }

      Agent.start_link(
        fn ->
          %{
            account: account.id,
            pid: pid,
            page: page,
            plugin: plugin,
            allowed: true,
            empty: false
          }
        end,
        name: __MODULE__
      )
    end

    def update(fun), do: Agent.update(__MODULE__, fun)
    def state, do: Agent.get(__MODULE__, & &1)

    def visible(%{scope: scope}, slot), do: visible(scope, slot)

    def visible(scope, :dashboard) do
      s = state()
      if scope.account.id == s.account and s.allowed, do: {:ok, [s.page]}, else: {:error, :denied}
    end

    def read(scope, "acme.loyalty", "balance", %{}, :page) do
      send(state().pid, {:read, scope.account.id})

      {:ok,
       %{
         generation: state().page.generation,
         details: [{"Balance", 42}],
         columns: [{"id", "Order"}],
         rows: [%{"id" => String.duplicate("x", 200)}]
       }}
    end

    def write(scope, id, op, generation, input, :page) do
      send(state().pid, {:write, scope.account.id, id, op, generation, input})
      {:ok, %{}}
    end

    def list(_), do: {:ok, if(state().empty, do: [], else: [state().plugin])}
    def get(_, "acme.loyalty"), do: {:ok, state().plugin}

    def enable(_, _, %{settings: %{"points" => 13}}, _),
      do: {:error, %{path: ["settings", "points"], code: :range, detail: "SENTINEL"}}

    def enable(_, id, attrs, rev), do: change(:enable, id, attrs, rev)
    def configure(_, id, attrs, rev), do: change(:configure, id, attrs, rev)
    def disable(_, id, rev), do: change(:disable, id, nil, rev)

    defp change(kind, id, attrs, rev) do
      send(state().pid, {kind, id, attrs, rev})

      update(fn s ->
        %{s | plugin: %{s.plugin | enabled: kind != :disable, revision: rev + 1}}
      end)

      {:ok, %{}}
    end

    def inventory(_),
      do:
        {:ok,
         [
           %{
             id: "acme.loyalty",
             version: "1.0",
             readiness: "Blocked",
             activation: :managed,
             assignments: "2 accounts",
             unavailable: ["mail"]
           }
         ]}
  end

  setup do
    user = user_fixture()
    account = account_fixture(%{name: "Example"})
    account_user_fixture(user, account, :owner)
    {:ok, _} = Fixture.start(account, self())
    configure(PluginHost, Fixture)
    base = "/dashboard/accounts/#{account.slug}"
    index = base <> "/plugins"
    detail = index <> "/acme.loyalty"

    %{
      conn: log_in_user(build_conn(), user),
      account: account,
      user: user,
      base: base,
      index: index,
      detail: detail,
      page: detail <> "/pages/points"
    }
  end

  defp configure(key, value) do
    previous = Application.fetch_env(:goodbase_web, key)
    Application.put_env(:goodbase_web, key, value)

    on_exit(fn ->
      case previous do
        :error -> Application.delete_env(:goodbase_web, key)
        {:ok, old} -> Application.put_env(:goodbase_web, key, old)
      end
    end)
  end

  defmodule Workspace do
    use GoodBaseWeb, :html
    alias GoodBaseWeb.Dashboard

    def render(assigns) do
      ~H"""
      <Dashboard.navigation context={@dashboard} orientation={:horizontal} id="tabs" />
      <main id="main">{@inner_content}</main>
      """
    end
  end

  test "custom navigation preserves static links when a dynamic collection fails", c do
    configure(:dashboard_layouts, workspace: {Workspace, :render})
    configure(:dashboard_layout, :workspace)
    extra = %{slot: :dashboard, key: "first", label: "First", order: 1}
    Fixture.update(&update_in(&1.page.menu, fn menu -> menu ++ [extra] end))
    {:ok, view, _} = live(c.conn, c.page)
    assert has_element?(view, "a[id^='tabs-dynamic-'][aria-current=page]", "Points")
    assert render(view) =~ ~r/First.*Points &lt;earned&gt;/s
    Fixture.update(&update_in(&1.page.menu, fn menu -> menu ++ [extra] end))
    view |> element("#refresh-page") |> render_click()
    assert has_element?(view, "#tabs-dashboard")
    refute has_element?(view, "a[id^='tabs-dynamic-'][href='#{c.page}']")
  end

  test "both mounts resolve the read, links stay local and actions bind to the page", c do
    {:ok, view, html} = live(c.conn, c.page)
    assert_receive {:read, _}
    assert_receive {:read, _}
    assert html =~ "Points &lt;earned&gt;"
    assert has_element?(view, "a[href='#{c.page}'][aria-current=page]")
    assert has_element?(view, "#dashboard-account-menu a[href='#{c.page}']", "My points")
    assert has_element?(view, "#plugin-results", String.duplicate("x", 200))
    view |> form("#plugin-action-0", input: %{points: "10"}) |> render_submit()
    assert_receive {:write, account, "acme.loyalty", "adjust", 7, %{"points" => 10}}
    assert account == c.account.id
    refute_received {:write, _, _, _, _, _}
  end

  test "a missed invalidation and a remount cannot revive an old form", c do
    disconnected = get(c.conn, c.page)
    {:ok, view, _} = live(disconnected)

    old =
      view
      |> element("#plugin-action-0 input[name=token]")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("value")
      |> hd()

    Fixture.update(&put_in(&1.page.generation, 8))
    view |> form("#plugin-action-0", input: %{points: "5"}) |> render_submit()
    assert_redirect(view, c.base)
    {:ok, fresh, _} = live(disconnected)
    render_submit(fresh, "save", %{"token" => old, "input" => %{"points" => "5"}})
    assert_redirect(fresh, c.base)
    refute_received {:write, _, _, _, _, _}
  end

  test "reconnecting with the same signed session rechecks revoked page access", c do
    disconnected = get(c.conn, c.page)
    {:ok, view, _} = live(disconnected)
    assert has_element?(view, "#plugin-results")
    GenServer.stop(view.pid)
    Fixture.update(&%{&1 | allowed: false})
    assert {:error, {:live_redirect, %{to: to}}} = live(disconnected)
    assert to == c.base
  end

  test "account hints reload access and copied URLs fail closed", c do
    other = account_fixture()
    account_user_fixture(c.user, other, :member)
    {:ok, view, _} = live(c.conn, c.page)
    send(view.pid, {:binding_changed, other.id, "acme.loyalty", 2})
    assert has_element?(view, "#plugin-page")
    Fixture.update(&%{&1 | allowed: false})
    Reconciler.notify(c.account.id, "acme.loyalty", 3)
    assert_redirect(view, c.base)
    assert {:error, _} = live(c.conn, String.replace(c.page, c.account.slug, other.slug))
    assert {:error, _} = live(c.conn, c.page)
    assert {:error, _} = live(c.conn, "/dashboard/accounts/#{other.slug}/plugins")
  end

  test "enable, configure and confirmed disable carry observed revisions", c do
    {:ok, index, _} = live(c.conn, c.index)
    assert has_element?(index, "#installed-plugins", "Disabled")
    assert has_element?(index, "#sidebar-plugins")
    {:ok, view, html} = live(c.conn, c.detail)
    assert html =~ "Reconciliation pending"
    refute html =~ "SENTINEL"

    assert view |> element("#plugin-config") |> render_change(%{"input" => %{"points" => "100"}}) =~
             "valid value"

    view
    |> form("#plugin-config", input: %{points: "12"}, secret_refs: %{credential: "0"})
    |> render_submit()

    assert_receive {:enable, "acme.loyalty",
                    %{
                      settings: %{"points" => 12},
                      secret_refs: %{"credential" => {:replace, "SENTINEL"}}
                    }, 0}

    refute render(view) =~ "SENTINEL"
    Fixture.update(&put_in(&1.plugin.deliveries, 2))
    view |> form("#plugin-config", input: %{points: "8"}) |> render_submit()
    assert_receive {:configure, _, %{secret_refs: %{"credential" => :keep}}, 1}
    view |> element("#disable-plugin") |> render_click()
    assert has_element?(view, "#disable-dialog[phx-key=Escape]", "award stale")
    view |> element("#disable-dialog-confirm") |> render_click()
    assert_receive {:disable, _, nil, 2}
    refute Fixture.state().plugin.enabled
  end

  test "disable requires a current confirmation and a stale choice cannot be replaced", c do
    Fixture.update(&put_in(&1.plugin.enabled, true))
    {:ok, view, _} = live(c.conn, c.detail)
    render_click(view, "disable")
    refute_received {:disable, _, _, _}
    view |> element("#disable-plugin") |> render_click()
    Fixture.update(&put_in(&1.plugin.revision, 5))
    view |> element("#disable-dialog-confirm") |> render_click()
    refute_received {:disable, _, _, _}
    refute has_element?(view, "#disable-dialog")
    Fixture.update(&put_in(&1.plugin.secrets, []))
    view |> form("#plugin-config", secret_refs: %{credential: "0"}) |> render_submit()
    refute_received {:configure, _, _, _}
  end

  test "S field errors use safe messages at the affected input", c do
    {:ok, view, _} = live(c.conn, c.detail)
    html = view |> form("#plugin-config", input: %{points: "13"}) |> render_submit()
    assert html =~ "Check this setting"
    refute html =~ "SENTINEL"
    assert has_element?(view, "#plugin-config-points[aria-invalid=true][aria-describedby]")
    refute Fixture.state().plugin.enabled
  end

  test "read-only inspection shows settings and presence without controls", c do
    Fixture.update(&put_in(&1.plugin.manage, false))
    {:ok, view, html} = live(c.conn, c.detail)
    assert has_element?(view, "#plugins dd", "9")
    assert has_element?(view, "#plugins dd", "Present")
    refute html =~ "SENTINEL"
    refute has_element?(view, "#plugin-config")
    refute has_element?(view, "#disable-plugin")
  end

  test "unknown settings and an unsupported credential store block writes", c do
    {:ok, view, _} = live(c.conn, c.detail)

    view
    |> element("#plugin-config")
    |> render_submit(%{"input" => %{"points" => "7", "extra" => "bad"}})

    refute_received {:enable, _, _, _}

    Fixture.update(
      &put_in(&1.plugin.secrets, [%{key: "credential", label: "Credential", present: false}])
    )

    view |> element("#refresh-plugins") |> render_click()
    refute has_element?(view, "#plugin-config")
  end

  test "stale revision, unsupported fields and revoked grants prevent management", c do
    {:ok, view, _} = live(c.conn, c.detail)
    Fixture.update(&put_in(&1.plugin.revision, 3))
    view |> form("#plugin-config", input: %{points: "8"}) |> render_submit()
    assert render(view) =~ "Review the current"
    Fixture.update(&put_in(&1.plugin.fields, [%{type: :secret}]))
    view |> element("#refresh-plugins") |> render_click()
    refute has_element?(view, "#plugin-config")
    Fixture.update(&put_in(&1.plugin.manage, false))
    render_submit(view, "save", %{})
    refute_received {:enable, _, _, _}
  end

  test "empty discovery differs from absent services and retains static navigation", c do
    Fixture.update(&%{&1 | empty: true})
    {:ok, index, html} = live(c.conn, c.index)
    assert html =~ "No plugins installed"
    Application.put_env(:goodbase_web, PluginHost, Missing)
    assert index |> element("#refresh-plugins") |> render_click() =~ "information unavailable"
    assert has_element?(index, "#sidebar-dashboard")
    refute has_element?(index, "a[href='#{c.page}']")
    assert {:error, _} = live(c.conn, c.page)
  end

  test "removing the member closes an already connected page", c do
    member = user_fixture()
    membership = account_user_fixture(member, c.account, :member)
    {:ok, view, _} = live(log_in_user(build_conn(), member), c.page)
    scope = AuthorizationFixtures.account_scope_fixture(c.user, c.account)
    Accounts.delete_account_member(scope, membership.id)
    assert_redirect(view, "/dashboard")
  end

  test "unknown fields cannot select another operation or account", c do
    {:ok, view, _} = live(c.conn, c.page)

    view
    |> element("#plugin-action-0")
    |> render_submit(%{
      "input" => %{"points" => "7", "account_id" => "other"},
      "operation" => "delete"
    })

    assert_redirect(view, c.base)
    refute_received {:write, _, _, _, _, _}
  end

  test "deployment inventory is read-only behind the real admin gate", c do
    assert_error_sent 404, fn -> get(c.conn, "/admin/plugins") end
    {:ok, view, html} = live(log_in_user(build_conn(), superadmin_fixture()), "/admin/plugins")
    assert has_element?(view, "#release-plugins", "Blocked")
    assert html =~ "mail"
    refute has_element?(view, "#plugin-inventory form")
  end
end
