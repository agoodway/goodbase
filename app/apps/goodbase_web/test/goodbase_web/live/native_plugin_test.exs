Code.require_file(
  "../../../../goodbase/test/fixtures/plugins/acme_native/lib/browser.ex",
  __DIR__
)

defmodule GoodBaseWeb.NativePluginTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import GoodBase.AuthorizationFixtures
  import GoodBase.QueryBudget
  import GoodBaseWeb.ConnCase, only: [log_in_user: 2]
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Hooks, Plugins, Repo, TestEnv}
  alias GoodBase.Plugins.{Access, Administration, Registration}
  alias GoodBaseWeb.{Dashboard, Layouts, PluginHost, PluginMount}
  @endpoint GoodBaseWeb.Endpoint
  @id "acme.native"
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
  defdelegate registrations(), to: AcmeNative.Browser

  # As an authorization policy, refuses the plugin's link.
  def authorize(_, _, %{plugin_id: @id, channel: :navigation}), do: :deny
  def authorize(_, _, _), do: :continue

  defp unapproved(entries),
    do: for({binding, entry} <- entries, do: {%{binding | capabilities: []}, entry})

  defp acme_section(scope) do
    member = PluginHost.member(scope, scope.account)
    List.keyfind(Layouts.dashboard_nav_sections(scope, scope.account, member), :acme, 0)
  end

  setup do
    Sandbox.mode(Repo, :auto)
    old = Hooks.runtime()

    :ok =
      :application.load(
        {:application, :browser_fixture,
         [vsn: ~c"1.0.0", modules: [__MODULE__, AcmeNative.Browser]]}
      )

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Application.unload(:browser_fixture)
      Sandbox.mode(Repo, :manual)
    end)

    record = %{
      id: @id,
      app: :browser_fixture,
      entry: __MODULE__,
      grants: [],
      activation: :account,
      allowed_kinds: [:browser_router, :navigation]
    }

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [record],
      registration_validators: [browser_router: PluginMount, navigation: PluginMount]
    )

    Hooks.validate!()
    %{user: user, account: account} = member_with_template_role("owner")

    on_exit(fn ->
      Repo.delete!(account)
      Repo.delete!(user)
    end)

    attrs = %{
      contract_id: Plugins.catalog().activation[@id].contract_id,
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: ["browse"]
    }

    %{
      conn: log_in_user(build_conn(), user),
      scope: account_scope_fixture(user, account),
      path: "/dashboard/accounts/#{account.slug}/native",
      attrs: attrs
    }
  end

  test "navigation, direct mounts and events follow the pinned activation", %{
    scope: scope,
    conn: conn,
    path: path,
    attrs: attrs
  } do
    refute acme_section(scope)
    assert redirected_to(get(conn, path)) == "/dashboard"
    assert {:ok, _} = Administration.enable(scope, @id, attrs, 0)

    assert {:acme, "Acme", [native: item]} =
             acme_section(scope)

    assert item[:href] == path
    assert html_response(get(conn, path), 200) =~ "First item"
    assert {:ok, view, html} = live(conn, path <> "/1")
    assert html =~ "Item 1"
    assert render_click(view, "count") =~ "Count 1"

    :sys.replace_state(view.pid, fn state ->
      Phoenix.PubSub.unsubscribe(GoodBase.PubSub, "goodbase:plugins")
      state
    end)

    GoodBase.PluginAccessFixtures.cycle!(scope, @id, attrs)
    send(view.pid, {:binding_changed, Ecto.UUID.generate(), @id, 2})
    send(view.pid, {:binding_changed, scope.account.id, "other.plugin", 2})
    assert render(view) =~ "Count 1"
    assert {:error, {:redirect, %{to: "/dashboard"}}} = render_click(view, "count")
  end

  test "one lookup decides every plugin link in a render", %{scope: scope, attrs: attrs} do
    assert {:ok, _} = Administration.enable(scope, @id, attrs, 0)
    member = PluginHost.member(scope, scope.account)

    sections =
      assert_query_budget(0, fn ->
        Layouts.dashboard_nav_sections(scope, scope.account, member)
      end)

    assert List.keymember?(sections, :acme, 0)

    # A permission still shows the link while impersonating.
    [row] = Registration.list(Plugins.current(), :navigation)
    assert Access.visible?(put_in(member.scope.impersonator, %{user: scope.user}), row)

    # Neither an unapproved capability nor a missing permission does.
    refute Access.visible?(update_in(member.entries, &unapproved/1), row)
    refute Access.visible?(put_in(member.scope.permissions, MapSet.new()), row)

    # The account twice, the membership, its roles, the bindings and the plugin.
    assigns = %{current_scope: scope, current_account: scope.account, dashboard_accounts: []}
    context = assert_query_budget(6, fn -> Dashboard.context(assigns) end)
    assert List.keymember?(context.navigation, :acme, 0)
  end

  test "a policy that refuses a plugin's link hides it", %{scope: scope, attrs: attrs} do
    assert {:ok, _} = Administration.enable(scope, @id, attrs, 0)
    assert acme_section(scope)
    TestEnv.put_env_on_exit(:goodbase, :extra_authorization_policies, acme: __MODULE__)
    refute acme_section(scope)
  end

  test "async results cannot reach a replaced activation", ctx do
    assert {:ok, _} = Administration.enable(ctx.scope, @id, ctx.attrs, 0)
    assert {:ok, view, _} = live(ctx.conn, ctx.path)

    :sys.replace_state(view.pid, fn state ->
      Phoenix.PubSub.unsubscribe(GoodBase.PubSub, "goodbase:plugins")
      state
    end)

    send(view.pid, {:load, self()})
    assert_receive {:loading, task}, 1000
    GoodBase.PluginAccessFixtures.cycle!(ctx.scope, @id, ctx.attrs)
    send(task, :finish)
    assert_redirect(view, "/dashboard", 2000)
    refute_received :delivered
  end

  test "permission changes hide links and redirect open pages", %{
    scope: scope,
    conn: conn,
    path: path,
    attrs: attrs
  } do
    assert {:ok, _} = Administration.enable(scope, @id, attrs, 0)
    assert {:ok, view, _} = live(conn, path)
    assert {:ok, _} = GoodBase.Authorization.set_account_permissions(scope.account, :custom, [])
    assert_redirect(view, "/dashboard", 2000)
    refute acme_section(scope)
    assert redirected_to(get(conn, path)) == "/dashboard"
  end

  test "a disconnected response cannot connect after disable", %{
    scope: scope,
    conn: conn,
    path: path,
    attrs: attrs
  } do
    assert {:ok, binding} = Administration.enable(scope, @id, attrs, 0)
    response = get(conn, path)
    assert html_response(response, 200) =~ "First item"
    assert {:ok, _} = Administration.disable(scope, @id, binding.revision)
    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(response)
  end

  test "binding notifications redirect a connected page", %{
    scope: scope,
    conn: conn,
    path: path,
    attrs: attrs
  } do
    assert {:ok, _} = Administration.enable(scope, @id, attrs, 0)
    assert {:ok, view, _} = live(conn, path)
    GoodBase.PluginAccessFixtures.cycle!(scope, @id, attrs)
    assert_redirect(view, "/dashboard", 2000)
  end

  test "permission revocation also blocks handle_event if the broadcast was missed", %{
    scope: scope,
    conn: conn,
    path: path,
    attrs: attrs
  } do
    assert {:ok, _} = Administration.enable(scope, @id, attrs, 0)
    assert {:ok, view, _} = live(conn, path)

    _ =
      :sys.replace_state(view.pid, fn state ->
        Phoenix.PubSub.unsubscribe(
          GoodBase.PubSub,
          GoodBase.Authorization.permissions_topic(scope.account.id)
        )

        state
      end)

    assert {:ok, _} = GoodBase.Authorization.set_account_permissions(scope.account, :custom, [])
    assert {:error, {:redirect, %{to: "/dashboard"}}} = render_click(view, "count")
  end
end

defmodule GoodBaseWeb.NativePlugTest do
  use ExUnit.Case, async: false
  alias GoodBase.Plugins
  alias GoodBase.Plugins.{Catalog, Registration}
  alias GoodBaseWeb.{PluginMount, RouterRegistry}
  alias GoodBaseWeb.Plugs.ConfiguredPlugs

  defmodule Router do
    use Phoenix.Router
    get "/api/v1/native/:id/vcard", GoodBaseWeb.PageController, :home
  end

  def init(opts), do: opts
  def call(conn, _), do: Plug.Conn.put_req_header(conn, "accept", "application/json")

  defp row(kind, module) do
    %Registration{
      plugin_id: "acme.native",
      kind: kind,
      key: "native",
      capability: "read",
      options: %{prefix: "/api/v1/native", module: module}
    }
  end

  defp catalog(rows),
    do: %Catalog{order: ["acme.native"], by_id: %{"acme.native" => %{registrations: rows}}}

  test "post-session negotiation is isolated to requests routed to the owner" do
    plug = row(:post_session_plug, __MODULE__)
    candidate = catalog([row(:api_router, Router), plug])
    assert :ok = PluginMount.validate!(plug)
    assert :ok = PluginMount.validate_catalog!(candidate)

    assert_raise ArgumentError, ~r/acme.native.post_session_plug/, fn ->
      PluginMount.validate_catalog!(catalog([plug]))
    end

    Plugins.with_candidate(candidate, fn ->
      for path <- [
            "/api/v1/native/1/vcard",
            "/api/v1/native/1",
            "/api/v1/native2/1/vcard",
            "/dashboard"
          ] do
        conn =
          Plug.Test.conn(:get, path)
          |> Plug.Conn.put_req_header("accept", "text/vcard")
          |> ConfiguredPlugs.call(:post_session_plugs)

        expected = if path == "/api/v1/native/1/vcard", do: "application/json", else: "text/vcard"
        assert Plug.Conn.get_req_header(conn, "accept") == [expected]
      end
    end)
  end

  test "both owners appear for browser and navigation collisions" do
    for spec <- AcmeNative.Browser.registrations() do
      rows =
        for id <- ["acme.native", "other.native"],
            do: struct!(Registration, Map.put(spec, :plugin_id, id))

      assert_raise ArgumentError, ~r/acme.native.*other.native/, fn ->
        RouterRegistry.validate_catalog!(catalog(rows))
      end
    end
  end

  defmodule UnpipedBrowserRouter do
    use Phoenix.Router
    get "/dashboard/accounts/:account_slug/unpiped", GoodBaseWeb.PageController, :home
  end

  defmodule EmptyBrowserRouter do
    use Phoenix.Router
  end

  defmodule PipedNoPolicyRouter do
    use GoodBaseWeb.BrowserRouter

    account_scope GoodBaseWeb do
      get "/nopolicy", PageController, :home
    end
  end

  test "browser router admission rejects missing :load_account, empty routers, bad prefixes, missing policies and unmatched navigation" do
    prefix = "/dashboard/accounts/:account_slug/unpiped"

    assert :error =
             PluginMount.validate!(%Registration{
               plugin_id: "acme.native",
               kind: :browser_router,
               key: "unpiped",
               capability: "read",
               options: %{module: UnpipedBrowserRouter, prefix: prefix}
             })

    assert :error =
             PluginMount.validate!(%Registration{
               plugin_id: "acme.native",
               kind: :browser_router,
               key: "empty",
               capability: "read",
               options: %{module: EmptyBrowserRouter, prefix: prefix}
             })

    assert :error =
             PluginMount.validate!(%Registration{
               plugin_id: "acme.native",
               kind: :browser_router,
               key: "badprefix",
               capability: "read",
               options: %{module: PipedNoPolicyRouter, prefix: "/admin/nopolicy"}
             })

    router_row = %Registration{
      plugin_id: "acme.native",
      kind: :browser_router,
      key: "nopolicy",
      capability: "read",
      options: %{
        module: PipedNoPolicyRouter,
        prefix: "/dashboard/accounts/:account_slug/nopolicy"
      }
    }

    assert :ok = PluginMount.validate!(router_row)

    assert_raise ArgumentError, ~r/acme.native.browser_router.permission/, fn ->
      PluginMount.validate_catalog!(catalog([router_row]))
    end

    bad_nav = %Registration{
      plugin_id: "acme.native",
      kind: :navigation,
      key: "badnav",
      capability: "read",
      options: %{
        permission: "plugins:view",
        path: "/dashboard/accounts/:account_slug/nopolicy/missing",
        label: "Missing",
        icon: "hero-cube",
        section: :acme,
        section_label: "Acme"
      }
    }

    assert_raise ArgumentError, ~r/acme.native.navigation.path/, fn ->
      PluginMount.validate_catalog!(catalog([router_row, bad_nav]))
    end
  end
end

defmodule GoodBaseWeb.NativeAssetsTest do
  use ExUnit.Case, async: true
  alias GoodBase.Plugins.{Catalog, Registration}
  alias GoodBaseWeb.PluginAssets
  alias Mix.Tasks.Goodbase.Plugins.Assets
  @root Path.expand("../../../../goodbase/test/fixtures/plugins/acme_native", __DIR__)

  defp catalog(specs) do
    rows =
      for {id, spec} <- specs, into: %{} do
        row = struct!(Registration, Map.put(spec, :plugin_id, id))
        {id, %{app: :acme_native, registrations: [row]}}
      end

    %Catalog{order: Map.keys(rows), by_id: rows}
  end

  @tag :tmp_dir
  test "deterministic imports, Tailwind scanning, missing files and removal", %{tmp_dir: out} do
    [row] = AcmeNative.Browser.assets()
    installed = catalog([{"acme.native", row}])
    roots = %{acme_native: @root}

    generate = fn c ->
      Assets.generate!(c, roots, out)
      {File.read!(Path.join(out, "hooks.js")), File.read!(Path.join(out, "plugins.css"))}
    end

    {js, css} = files = generate.(installed)
    assert files == generate.(installed)
    assert js =~ "/assets/NativeItems.js"
    assert css =~ "/assets/items.css"
    assert css =~ "@source"
    assert css =~ "/lib"

    assert_raise ArgumentError, ~r/acme.native.*missing.css/, fn ->
      generate.(catalog([{"acme.native", put_in(row.options.css, ["missing.css"])}]))
    end

    assert_raise ArgumentError, ~r/NativeItems.*acme.native.*other.native/, fn ->
      PluginAssets.validate_catalog!(catalog([{"acme.native", row}, {"other.native", row}]))
    end

    {js, css} = generate.(catalog([]))
    refute js =~ "NativeItems"
    assert css == ""
  end
end
