defmodule GoodBaseWeb.PluginMountTest do
  use GoodBaseWeb.ConnCase, async: false
  import Phoenix.LiveViewTest, only: [live: 2, render_click: 2]
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  alias GoodBase.{Accounts, Hooks, Plugins, TestEnv}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Plugins.{Access, Host, Registration}

  alias GoodBaseWeb.AccountProfiles.AccountSpec

  alias GoodBaseWeb.{
    ApiRouter,
    ApiSpec,
    BrowserRouter,
    Layouts,
    PluginAdmin,
    PluginHost,
    PluginMount,
    PluginNavigation
  }

  @id "sample.routes"
  @account "/dashboard/accounts/:account_slug/sample"
  @admin "/admin/sample"
  @api "/api/v1/sample"

  defmodule PageLive do
    use GoodBaseWeb, :live_view
    def render(assigns), do: ~H"<div>Sample</div>"
    def handle_event("change", _, socket), do: {:noreply, socket}
  end

  defmodule Controller do
    use GoodBaseWeb, :controller
    def callback(conn, _), do: text(conn, get_session(conn, :state) || "none")
  end

  defmodule Public do
    use GoodBaseWeb.BrowserRouter
    import Phoenix.ConnTest, only: []

    public_scope nil do
      get "/sample/callback", Controller, :callback
      post "/sample/callback", Controller, :callback
    end

    authenticated_user_scope nil do
      live "/sample-user", PageLive, :show
    end
  end

  defmodule Admin do
    use GoodBaseWeb.BrowserRouter

    admin_scope nil do
      live "/sample", PageLive, :show
      live "/sample/:id", PageLive, :detail
    end
  end

  defmodule Member do
    use GoodBaseWeb.BrowserRouter

    account_scope nil do
      live "/sample", PageLive, :show
    end
  end

  defmodule ApiController do
    use GoodBaseWeb, :controller
    use OpenApiSpex.ControllerSpecs
    use GoodBaseWeb.ApiAccess
    access(:search, scope: :read, permission: nil)
    access(:secret, scope: :write, superadmin: true)
    operation(:search, operation_id: "sampleSearch", responses: [ok: "Result"])
    operation(:secret, operation_id: "sampleSecret", responses: [ok: "Result"])
    def search(conn, _), do: json(conn, %{account: conn.assigns.current_scope.account.id})
    def secret(conn, _), do: json(conn, %{ok: true})
  end

  defmodule Api do
    use GoodBaseWeb.ApiRouter
    import Phoenix.ConnTest, only: []

    scope "/api/v1/sample" do
      pipe_through :api_authenticated
      post "/", ApiController, :search
      get "/secret", ApiController, :secret
    end
  end

  def manifest,
    do: %{
      "format" => 1,
      "id" => @id,
      "version" => "1.0.0",
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }

  def handle(_, _, _, _), do: :ok

  def registrations do
    [
      %{
        kind: :public_router,
        key: "public",
        capability: nil,
        options: %{module: Public, prefixes: ["/sample", "/sample-user"]}
      },
      %{
        kind: :admin_router,
        key: "admin",
        capability: nil,
        options: %{module: Admin, prefix: @admin}
      },
      %{
        kind: :admin_navigation,
        key: "sample",
        capability: nil,
        options: %{item: :sample, group: :system, path: @admin, label: "Sample"}
      },
      %{
        kind: :user_menu,
        key: "personal",
        capability: nil,
        options: %{path: "/sample-user", label: "Personal", hide_while_impersonating: true}
      },
      %{
        kind: :browser_router,
        key: "member",
        capability: "member",
        owns: true,
        options: %{module: Member, prefixes: [@account]}
      },
      %{
        kind: :navigation,
        key: "sample",
        capability: "member",
        options: %{
          path: @account,
          permission: nil,
          policy: :member,
          item: :sample,
          section: :account,
          hide_while_impersonating: true
        }
      },
      %{
        kind: :api_router,
        key: "api",
        capability: "api",
        owns: true,
        options: %{module: Api, prefix: @api, policy: :actions}
      }
    ]
  end

  setup do
    old = Hooks.runtime()

    :ok =
      :application.load(
        {:application, :route_fixture,
         [vsn: ~c"1.0.0", modules: [__MODULE__, Public, Admin, Member, Api]]}
      )

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Application.unload(:route_fixture)
    end)

    kinds = Enum.map(registrations(), & &1.kind)
    validators = Application.fetch_env!(:goodbase, Plugins)[:registration_validators]

    record = %{
      id: @id,
      app: :route_fixture,
      entry: __MODULE__,
      grants: [],
      activation: :installation,
      allowed_kinds: kinds,
      registration_policies: %{
        {:navigation, "sample", :member} => %{{PageLive, :show} => :membership},
        {:api_router, "api", :actions} => %{
          {ApiController, :search} => {"api:read", :membership},
          {ApiController, :secret} => {"api:write", :superadmin}
        }
      }
    }

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [record],
      registration_validators: validators
    )

    Hooks.validate!()
    assert {:ok, %{@id => :active}} = Host.sync()
    on_exit(fn -> Plugins.Reconciler.repair() end)
    :ok
  end

  test "public dispatch preserves callback state and keeps signed-in pages private", %{conn: conn} do
    assert text_response(get(init_test_session(conn, state: "nonce"), "/sample/callback"), 200) ==
             "nonce"

    assert redirected_to(get(conn, "/sample-user")) =~ "log-in"
    refute Public in BrowserRouter.all_routers()
    assert Admin in BrowserRouter.all_routers()
  end

  test "public writes require a CSRF token", %{conn: conn} do
    assert_error_sent 403, fn ->
      post(put_private(conn, :plug_skip_csrf_protection, false), "/sample/callback", %{})
    end
  end

  test "disabled installations lose menus, endpoints and mounted callbacks", %{conn: conn} do
    admin = superadmin_fixture()
    scope = Scope.for_user(admin)
    assert {:ok, view, _} = live(log_in_user(conn, admin), @admin)
    assert List.keyfind(Layouts.user_menu_items(scope, nil), "personal", 0)

    refute List.keyfind(
             Layouts.user_menu_items(%{scope | impersonator: %{user: admin}}, nil),
             "personal",
             0
           )

    assert {:group, :system, group} = List.keyfind(Layouts.admin_nav_entries(), :system, 1)
    assert group[:items][:sample][:path] == @admin
    token = admin(scope, "api:write")
    assert {:ok, _} = Host.disable(scope, @id, Host.installation(@id).revision)
    assert_click_redirects(view)
    assert get(conn, "/sample/callback").status == 404
    assert get(conn, @admin).status == 404
    assert get(token, @api <> "/secret").status == 403
    assert PluginAdmin.entries([]) == []
    assert PluginAdmin.user_menu([]) == []
  end

  test "membership grants are scoped to the exact view and action" do
    cat = Plugins.catalog()
    [link] = Registration.list(cat, :navigation)
    [router] = Registration.list(cat, :browser_router)
    bad = %{link | policy_actions: %{{PageLive, :edit} => :membership}}

    assert_raise ArgumentError, ~r/policy/, fn ->
      PluginMount.validate_catalog!(put_in(cat.by_id[@id].registrations, [bad, router]))
    end
  end

  test "private OpenAPI follows the same membership grant as dispatch" do
    %{user: user, account: account} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)

    conn =
      build_conn()
      |> assign(:current_scope, scope)
      |> assign(:current_auth, %{scopes: ["api:read"]})

    assert AccountSpec.spec(conn).paths[@api].post.operationId ==
             "sampleSearch"

    GoodBase.Repo.delete!(scope.account_user)
    refute AccountSpec.spec(conn).paths[@api]
  end

  test "admin gates apply on direct requests and after demotion", %{conn: conn} do
    assert redirected_to(get(conn, @admin)) =~ "log-in"
    assert_error_sent 404, fn -> get(log_in_user(conn, user_fixture()), @admin) end
    admin = superadmin_fixture()
    assert {:ok, view, _} = live(log_in_user(conn, admin), @admin)
    assert {:ok, _} = Accounts.set_superadmin(admin, false)
    assert_click_redirects(view)
  end

  test "links require routes from the same admission and respect host overrides" do
    host = [
      system: [label: "System", items: [compute: [], search: []]],
      installation_integrations: []
    ]

    assert Keyword.keys(PluginAdmin.entries(host)[:system][:items]) == [
             :compute,
             :search,
             :sample
           ]

    assert PluginAdmin.entries(system: false)[:system] == false

    assert PluginAdmin.entries(system: [items: [sample: false]])[:system][:items][:sample] ==
             false

    assert PluginAdmin.user_menu(personal: false) == [personal: false]
    cat = Plugins.catalog()

    removed =
      update_in(
        cat.by_id[@id].registrations,
        &Enum.reject(&1, fn r -> r.kind == :admin_router end)
      )

    assert_raise ArgumentError, ~r/admin_navigation/, fn ->
      PluginMount.validate_catalog!(removed)
    end
  end

  test "membership links and actions require a live matching account", %{conn: conn} do
    %{user: user, account: account} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    path = "/dashboard/accounts/#{account.slug}/sample"

    link = fn scope, account ->
      nav = PluginNavigation.dashboard_nav([], PluginHost.member(scope, account))
      nav[:account][:items][:sample]
    end

    assert link.(scope, account)[:path] == @account
    refute link.(scope, account_fixture())
    refute link.(%{scope | impersonator: %{user: user}}, account)

    # Membership alone never shows a link to someone impersonating the member.
    [row] = Registration.list(Plugins.current(), :navigation)
    member = PluginHost.member(scope, account)
    assert Access.visible?(member, row)
    refute Access.visible?(put_in(member.scope.impersonator, %{user: user}), row)

    assert {:ok, view, _} = live(log_in_user(conn, user), path)
    GoodBase.Repo.delete!(scope.account_user)
    assert_click_redirects(view)
  end

  test "exact host actions preserve scope, account and operation IDs" do
    %{user: user, account: account} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    read = member(scope, "api:read")
    assert json_response(post(read, @api), 200)["account"] == account.id
    assert post(member(scope, "api:write"), @api).status == 403

    assert post(put_req_header(read, "x-goodbase-account", account_fixture().slug), @api).status ==
             404

    machine = account |> service_account_api_key_fixture() |> bearer()
    assert post(machine, @api).status == 403
    assert get(machine, @api <> "/secret").status == 403

    assert get(member(scope, "api:write"), @api <> "/secret").status == 403
    superadmin = Scope.for_user(superadmin_fixture())
    assert get(admin(superadmin, "api:read"), @api <> "/secret").status == 403
    assert get(admin(superadmin, "api:write"), @api <> "/secret").status == 200
    assert ApiSpec.spec(:all).paths[@api].post.operationId == "sampleSearch"
    assert ApiSpec.spec(:all).paths[@api <> "/secret"].get.operationId == "sampleSecret"
    cat = Plugins.catalog()
    [row] = Registration.list(cat, :api_router)
    bad = %{row | policy_actions: %{{ApiController, :search} => {"api:write", :membership}}}

    assert_raise ArgumentError, fn ->
      ApiRouter.validate_catalog!(put_in(cat.by_id[@id].registrations, [bad]))
    end
  end

  test "PluginMount.revalidate/2 preserves valid member and installation sockets across unrelated permission changes and rejects revocation or disablement" do
    %{user: user, account: account} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    [browser_row] = Registration.list(Plugins.catalog(), :browser_router)
    [admin_row] = Registration.list(Plugins.catalog(), :admin_router)

    # 1. {:member, ...} ref
    assert {:ok, {:member, _, _, _} = member_ref} =
             GoodBaseWeb.PluginMount.membership(scope, browser_row)

    member_socket = %Phoenix.LiveView.Socket{
      router: Account,
      view: PageLive,
      assigns: %{live_action: :show, current_scope: scope},
      private: %{plugin_access: member_ref}
    }

    unrelated_scope = %{scope | permissions: MapSet.put(scope.permissions, "unrelated:perm")}
    assert GoodBaseWeb.PluginMount.revalidate(member_socket, unrelated_scope)

    # 2. {:installation, ...} ref on admin route
    admin_user = superadmin_fixture()
    admin_scope = Scope.for_user(admin_user)
    generation = GoodBaseWeb.RouterRegistry.installation(admin_row)

    admin_socket = %Phoenix.LiveView.Socket{
      router: Admin,
      view: PageLive,
      assigns: %{live_action: :index, current_scope: admin_scope},
      private: %{plugin_access: {:installation, admin_row, generation}}
    }

    assert GoodBaseWeb.PluginMount.revalidate(admin_socket, admin_scope)

    # Superadmin revocation fails {:installation, ...}
    import Ecto.Query

    GoodBase.Repo.update_all(
      from(u in GoodBase.Accounts.User, where: u.id == ^admin_user.id),
      set: [superadmin: false]
    )

    refute GoodBaseWeb.PluginMount.revalidate(admin_socket, admin_scope)

    # Membership removal fails {:member, ...}
    GoodBase.Repo.delete!(scope.account_user)
    refute GoodBaseWeb.PluginMount.revalidate(member_socket, unrelated_scope)

    # Installation disablement fails {:installation, ...} even for a fresh superadmin
    fresh_admin = superadmin_fixture()
    fresh_admin_scope = Scope.for_user(fresh_admin)
    assert GoodBaseWeb.PluginMount.revalidate(admin_socket, fresh_admin_scope)

    inst = Host.installation(@id)
    assert {:ok, _} = Host.disable(fresh_admin_scope, @id, inst.revision)
    refute GoodBaseWeb.PluginMount.revalidate(admin_socket, fresh_admin_scope)
  end

  defp member(scope, grant) do
    scope.user
    |> oauth_access_token_fixture(scopes: [grant])
    |> bearer()
    |> put_req_header("x-goodbase-account", scope.account.slug)
  end

  defp admin(scope, grant) do
    {_key, token} = admin_api_key_fixture(scope.user, scopes: [grant])
    bearer(token)
  end

  defp bearer(token), do: put_req_header(build_conn(), "authorization", "Bearer " <> token)

  # LiveViewTest's proxy can exit while still linked to the test if the page redirects mid-click.
  defp assert_click_redirects(view) do
    Process.flag(:trap_exit, true)
    assert {:error, {:redirect, _}} = render_click(view, "change")
  end
end
