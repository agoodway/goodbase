Code.require_file("../../../../goodbase/test/fixtures/plugins/configuration.exs", __DIR__)

defmodule GoodBaseWeb.PluginIntegrationTest do
  use GoodBaseWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import GoodBase.AccountsFixtures
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Hooks, Plugins, TestEnv}
  alias GoodBase.Plugins.Host
  @entry SurfaceFixture.Loyalty
  @compile {:no_warn_undefined, SurfaceFixture.Loyalty}
  @id "acme.loyalty"

  def services, do: []
  def call(_, _, _, _), do: :ok
  def extensions, do: @entry.extensions()
  def surface_operations, do: ~w(balance adjust)
  def worker_keys, do: ["sync"]

  def tick("sync", ctx, services) do
    send(__MODULE__, {:tick, ctx.account_id, services})
    :ok
  end

  def surface(op, _, ref, input) do
    send(__MODULE__, {op, ref.account_id, input})
    @entry.handle(op, %{}, input, nil)
  end

  setup_all do
    source = Path.expand("../../../../goodbase/test/fixtures/surfaces", __DIR__)
    path = System.get_env("GOODBASE_SURFACE_PACKAGE", source)
    [{@entry, _}] = Code.compile_file("lib/loyalty.ex", path)
    :ok = :application.load({:application, :surface_fixture, [vsn: ~c"1.1.0", modules: [@entry]]})
    old = Hooks.runtime()

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Application.unload(:surface_fixture)
      :code.purge(@entry)
      :code.delete(@entry)
    end)

    record = %{
      id: @id,
      app: :surface_fixture,
      entry: @entry,
      adapter: __MODULE__,
      grants: [],
      activation: :account
    }

    TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [record])
    Hooks.validate!()
  end

  setup do
    Process.register(self(), __MODULE__)
    on_exit(fn -> Plugins.Reconciler.repair() end)
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    index = "/dashboard/accounts/#{account.slug}/plugins"

    %{
      conn: log_in_user(build_conn(), user),
      index: index,
      detail: index <> "/" <> @id,
      user: user,
      account: account
    }
  end

  def entries do
    version = Application.fetch_env!(:goodbase, __MODULE__)
    update_in(Plugins.Installed.entries(), [@id], &entry(&1, version))
  end

  defp entry(entry, :installation), do: %{entry | activation: :installation, native: true}

  defp entry(entry, version) do
    schema = GoodBase.PluginConfigurationFixtures.installed()
    fields = if version == 1, do: Map.delete(schema.fields, "active"), else: schema.fields
    %{entry | settings: fields, settings_version: version, secret_slots: schema.secret_slots}
  end

  defdelegate ready?(account, id), to: Plugins.Installed
  def choices(_, @id, "token"), do: {:ok, [{"Primary", "opaque-one"}, {"Rotated", "opaque-two"}]}

  def fetch(_, @id, "token", version, :verify) when version in ["opaque-one", "opaque-two"],
    do: {:ok, :verified}

  def fetch(_, @id, "token", _, :resolve), do: {:ok, "private-value"}

  defp install(version) do
    TestEnv.put_env_on_exit(:goodbase, __MODULE__, version)

    TestEnv.put_env_on_exit(:goodbase, Plugins.Activation,
      catalog: __MODULE__,
      secrets: __MODULE__
    )
  end

  test "installation inventory has no account controls", ctx do
    install(:installation)
    {:ok, _, html} = live(ctx.conn, ctx.index)
    assert html =~ "Host-managed"
    {:ok, view, html} = live(ctx.conn, ctx.detail)
    assert html =~ "Host-managed"
    refute has_element?(view, "#plugin-config")
    refute has_element?(view, "#disable-plugin")
  end

  test "another account opens a fresh editor without the previous draft", ctx do
    install(1)
    other = account_fixture()
    account_user_fixture(ctx.user, other, :owner)
    {:ok, view, _} = live(ctx.conn, ctx.detail)

    view
    |> form("#plugin-config", input: %{name: "draft"}, secret_refs: %{token: "1"})
    |> render_change()

    assert has_element?(view, "#plugin-config-name[value=draft]")
    {:ok, next, html} = live(ctx.conn, String.replace(ctx.detail, ctx.account.slug, other.slug))
    refute html =~ "draft"
    assert has_element?(next, "#secret-token option[value=keep][selected]")
  end

  test "settings survive a stale schema, upgrade and credential rotation", ctx do
    install(1)
    {:ok, view, html} = live(ctx.conn, ctx.detail)
    assert html =~ "Primary"
    refute html =~ "opaque-"
    assert has_element?(view, "#plugin-config-count[value='3'][min='1'][max='10']")

    assert view |> form("#plugin-config", input: %{name: "shop"}) |> render_submit() =~
             "Choose an available credential"

    assert has_element?(view, "#plugin-config-name[value=shop]")

    assert view
           |> form("#plugin-config",
             input: %{name: "shop", count: "6"},
             secret_refs: %{token: "0"}
           )
           |> render_submit() =~ "Plugin saved."

    assert has_element?(view, "#disable-plugin")
    Application.put_env(:goodbase, __MODULE__, 2)
    assert view |> form("#plugin-config") |> render_submit() =~ "Review the current settings"
    assert has_element?(view, "#plugin-config-active")
    html = view |> form("#plugin-config", secret_refs: %{token: "1"}) |> render_submit()
    assert html =~ "Plugin saved."
    refute html =~ "private-value"
    refute html =~ "opaque-"
    binding = GoodBase.Repo.get_by!(Plugins.Binding, account_id: ctx.account.id)
    assert binding.settings == %{"name" => "shop", "count" => 6, "active" => false}
    assert binding.secret_refs == %{"token" => "opaque-two"}
  end

  for mode <- [:installation, :managed] do
    test "a #{mode} plugin supplies an account page and worker without self-service", ctx do
      previous = Hooks.runtime()
      on_exit(fn -> :persistent_term.put(Hooks, previous) end)
      [record] = Application.fetch_env!(:goodbase, Plugins)[:admitted]

      TestEnv.put_env_on_exit(:goodbase, Plugins,
        admitted: [%{record | activation: unquote(mode)}]
      )

      Hooks.validate!()
      admin = Scope.for_user(superadmin_fixture())
      account = ctx.account.id
      assert {:ok, _} = Host.sync()
      retire = provision(unquote(mode), admin, account)
      Plugins.Reconciler.repair()
      assert_receive {:tick, ^account, services}, 3000
      assert {:ok, :active} = services.write.(fn -> {:ok, :active} end)
      assert {:ok, _, html} = live(ctx.conn, ctx.detail <> "/pages/points")
      assert html =~ ">10<"
      assert_received {"balance", ^account, %{}}
      assert {:ok, _} = retire.()
      assert {:error, :stale_binding} = services.write.(fn -> flunk("retired worker ran") end)
      Plugins.Reconciler.repair()
    end
  end

  defp provision(:installation, admin, _), do: fn -> Host.disable(admin, @id, 1) end

  defp provision(:managed, admin, account) do
    entry = Plugins.catalog().activation[@id]

    attrs = %{
      contract_id: entry.contract_id,
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: entry.capabilities
    }

    assert {:ok, _} = Host.assign(admin, account, @id, attrs, 0)

    fn ->
      GoodBase.Repo.query!("SELECT set_config('goodbase.plugin_read','off',true)")
      Host.revoke(admin, account, @id, 1)
    end
  end

  test "an owner approves selected operations and uses the admitted page", ctx do
    {:ok, _, index} = live(ctx.conn, ctx.index)
    assert index =~ @id
    {:ok, detail, _} = live(ctx.conn, ctx.detail)
    refute has_element?(detail, "#plugin-capabilities input[checked]")
    html = detail |> form("#plugin-config", capabilities: ~w(balance adjust)) |> render_submit()
    assert html =~ "Plugin saved."
    assert html =~ ctx.detail <> "/pages/points"
    {:ok, page, html} = live(ctx.conn, ctx.detail <> "/pages/points")
    assert html =~ ">10<"
    account_id = ctx.account.id
    assert_received {"balance", ^account_id, %{}}

    assert page |> form("#plugin-action-0", input: %{points: "5"}) |> render_submit() =~
             "Action completed."

    assert_received {"adjust", ^account_id, %{"points" => 5}}
  end

  test "a copied account URL cannot grant an outsider access to an approved read", ctx do
    {:ok, detail, _} = live(ctx.conn, ctx.detail)
    detail |> form("#plugin-config", capabilities: ["balance"]) |> render_submit()
    outsider = user_fixture()
    other = account_fixture()
    account_user_fixture(outsider, other, :owner)
    conn = log_in_user(build_conn(), outsider)
    assert {:error, _} = live(conn, ctx.detail <> "/pages/points")
    scope = GoodBase.AuthorizationFixtures.account_scope_fixture(outsider, other)

    assert {:error, _} =
             Plugins.Surfaces.read(%{scope | account: ctx.account}, @id, "balance", %{}, :page)

    refute_received {"balance", _, _}
  end

  test "deployment inventory shows the admitted release without account controls" do
    conn = log_in_user(build_conn(), superadmin_fixture())
    {:ok, view, _} = live(conn, "/admin/plugins")
    assert has_element?(view, "#release-plugins", @id)
    assert has_element?(view, "#release-plugins", "Ready")
    refute has_element?(view, "#plugin-inventory form")
  end

  test "diagnostics and disable impact follow the current worker lease", ctx do
    {:ok, detail, _} = live(ctx.conn, ctx.detail)
    assert has_element?(detail, "#plugin-diagnostics", "Check the hook delivery adapter")
    detail |> form("#plugin-config", capabilities: ["sync"]) |> render_submit()
    Plugins.Reconciler.repair()
    detail |> element("#refresh-plugins") |> render_click()

    assert has_element?(
             detail,
             "#plugin-diagnostics",
             "Worker sync (desired on, observed leased)"
           )

    detail |> element("#disable-plugin") |> render_click()
    assert has_element?(detail, "#disable-impact", "Worker sync")
    assert has_element?(detail, "#disable-impact", "Affected rules: None")
    assert has_element?(detail, "#disable-impact", "Revision 1")
    GoodBase.Repo.query!("SELECT set_config('goodbase.plugin_read','off',true)")
    detail |> element("#disable-dialog-confirm") |> render_click()
    refute has_element?(detail, "#disable-plugin")
  end

  test "unapproved writes are absent and disabling revokes page access", ctx do
    {:ok, detail, _} = live(ctx.conn, ctx.detail)
    detail |> form("#plugin-config", capabilities: ["balance"]) |> render_submit()
    {:ok, page, _} = live(ctx.conn, ctx.detail <> "/pages/points")
    refute has_element?(page, "#plugin-action-0")
    detail |> element("#disable-plugin") |> render_click()
    assert render_click(detail, "disable") =~ "Plugin saved."
    assert {:error, {:live_redirect, _}} = live(ctx.conn, ctx.detail <> "/pages/points")
  end
end
