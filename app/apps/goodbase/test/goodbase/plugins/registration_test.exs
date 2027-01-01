Code.require_file("../../fixtures/plugins/acme_native/lib/plugin.ex", __DIR__)

defmodule GoodBase.Plugins.RegistrationTest do
  use ExUnit.Case, async: false
  alias AcmeNative.Plugin
  alias GoodBase.Plugins.{Catalog, History, NoServices}
  alias Mix.Tasks.Goodbase.Plugins.Check

  defmodule Migration do
    use GoodBase.DataMigration, owner: "acme.native", version: 1
    @impl true
    def run_batch(_, _, _), do: raise("unexpected execution")
  end

  @record %{
    activation: :installation,
    id: "acme.native",
    app: :acme_native,
    entry: Plugin,
    grants: []
  }

  setup do
    :ok =
      :application.load(
        {:application, :acme_native,
         [vsn: ~c"1.0.0", modules: [Plugin, AcmeNative.Second, Migration]]}
      )

    on_exit(fn -> Application.unload(:acme_native) end)
  end

  defp build(records), do: Catalog.build!(records, %GoodBase.Hooks.Catalog{})

  test "admission is explicit, closed and defaults to no services" do
    build([])
    refute_received :registrations
    assert_raise ArgumentError, fn -> build([@record, @record]) end
    refute_received :registrations
    p = build([@record]).by_id[@record.id]
    assert_received :registrations
    assert p.activation == :installation
    assert p.contract_id == "fc7ce2842ad74d7f33d38791b47c04ad99e2734c2e4bde56f3f938e024be73bd"
    assert p.adapter == NoServices
    assert [] == NoServices.services()
    assert {:error, _} = NoServices.call(nil, "x", "write", %{})

    for bad <- [
          %{activation: :other},
          %{allowed_kinds: [:unknown]},
          %{unknown: true},
          %{grants: ["write"]},
          %{entry: String}
        ] do
      assert_raise ArgumentError, fn -> build([Map.merge(@record, bad)]) end
    end
  end

  alias GoodBase.Plugins.{Installed, Registration}
  def validate!(%{key: key}) when key in ["native", "second"], do: :ok

  defp native(rows, mode \\ :account) do
    Process.put(Plugin, rows)
    build([Map.merge(@record, %{activation: mode, allowed_kinds: Map.keys(Plugin.examples())})])
  end

  defp consumers do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, GoodBase.Plugins,
      registration_validators: Enum.map(Map.keys(Plugin.examples()), &{&1, __MODULE__})
    )
  end

  test "installation migrations need a validator, explicit admission and a package-local module" do
    row = %{
      kind: :data_migration,
      key: "backfill_labels",
      capability: nil,
      owns: false,
      revision: 1,
      options: %{module: Migration}
    }

    record = Map.put(@record, :allowed_kinds, [:data_migration])
    Process.put(Plugin, [row])
    GoodBase.TestEnv.put_env_on_exit(:goodbase, GoodBase.Plugins, registration_validators: [])

    assert_raise ArgumentError,
                 ~r/allowed_kinds: .*Add :data_migration to .*config\/user_app\.exs/,
                 fn -> build([@record]) end

    assert_raise ArgumentError, ~r/unsupported/, fn -> build([record]) end

    GoodBase.TestEnv.put_env_on_exit(:goodbase, GoodBase.Plugins,
      registration_validators: [data_migration: GoodBase.DataMigration.PluginSource]
    )

    catalog = build([record])
    assert [%{plugin_id: "acme.native"}] = Registration.list(catalog, :data_migration)
    fingerprint = History.check!(catalog, [], %{}).fingerprint
    Process.put(Plugin, [%{row | revision: 2}])
    refute History.check!(build([record]), [], %{}).fingerprint == fingerprint

    for bad <- [
          %{row | owns: true},
          %{row | capability: "read"},
          %{row | revision: 0},
          %{row | options: %{}},
          put_in(row.options.module, String),
          put_in(row.options.module, Plugin),
          put_in(row.options[:owner], "host"),
          Map.put(row, :owner, "host")
        ] do
      Process.put(Plugin, [bad])
      assert_raise ArgumentError, fn -> build([record]) end
    end
  end

  test "every kind needs approval and an implemented consumer" do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, GoodBase.Plugins, registration_validators: [])

    for {kind, row} <- Plugin.examples() do
      Process.put(Plugin, [row])
      assert_raise ArgumentError, ~r/allowed_kinds/, fn -> build([@record]) end
      assert_raise ArgumentError, ~r/unsupported/, fn -> native([row]) end
      assert kind in Registration.kinds()
    end

    consumers()
    rows = Map.values(Plugin.examples()) |> Enum.reject(&(&1.kind == :services))
    c = native(rows)

    for row <- rows do
      assert [%{plugin_id: "acme.native", options: opts}] = Registration.list(c, row.kind)
      assert opts == row.options
      assert_raise ArgumentError, fn -> native([%{row | options: %{}}]) end
    end

    refute Jason.encode!(Catalog.public(c)) =~ "AcmeNative"
    browser = Plugin.examples().browser_router

    assert_raise ArgumentError, ~r/module/, fn ->
      native([put_in(browser.options.module, String)])
    end
  end

  test "account route templates admit only the host account parameter" do
    consumers()
    row = Plugin.examples().browser_router
    prefix = "/dashboard/accounts/:account_slug/native"
    assert native([put_in(row.options.prefix, prefix)])

    for bad <- [prefix <> "/..", prefix <> "/:id", "/dashboard/accounts/:other/native"] do
      assert_raise ArgumentError, fn -> native([put_in(row.options.prefix, bad)]) end
    end
  end

  test "local capability ownership, stable contract and mode projection" do
    consumers()
    %{browser_router: b, api_router: a, navigation: n, runtime: r} = Plugin.examples()
    c = native([b, a, n, r])
    digest = c.by_id[@record.id].contract_id
    assert digest == native([r, n, a, b]).by_id[@record.id].contract_id
    assert %{activation: :account, capabilities: ["read"]} = Installed.build!(c)[@record.id]

    for changed <- [
          native([b, a, n, r], :installation),
          native([%{b | revision: 2}, a, n, r]),
          native([%{b | owns: false}, %{a | owns: true}, n, r])
        ] do
      refute changed.by_id[@record.id].contract_id == digest
    end

    for rows <- [
          [a],
          [b, b],
          [b, %{a | owns: true}],
          [b, %{a | capability: "other.read"}],
          [%{r | owns: true}]
        ] do
      assert_raise ArgumentError, fn -> native(rows) end
    end

    for kind <- [:runtime] do
      row = Plugin.examples()[kind]
      row = if kind == :runtime, do: put_in(row.options.scope, :account), else: row
      assert_raise ArgumentError, ~r/#{kind}/, fn -> native([b, row], :installation) end
    end
  end

  alias GoodBase.{Plugins, TestEnv, Workloads}

  test "only installed packages extend external workload selection" do
    consumers()
    row = Plugin.examples().workload
    TestEnv.put_env_on_exit(:goodbase, :extra_workloads, [])
    keys = Workloads.Catalog.list(native([row]))
    assert keys == [{:acme_native, :imports}]
    assert Workloads.select!(keys, "none") == MapSet.new()

    for selector <- ["all", "acme_native", "acme_native:imports"] do
      assert Workloads.select!(keys, selector) == MapSet.new(keys)
    end

    assert_raise ArgumentError, fn -> Workloads.select!(keys ++ keys, "all") end

    assert_raise ArgumentError, fn ->
      Workloads.select!(Workloads.Catalog.list(build([])), "acme_native")
    end

    assert_raise ArgumentError, fn ->
      Workloads.Catalog.list(native([row, %{row | key: "second"}]))
    end
  end

  test "boot rejects a bad selector before publication or child startup" do
    old = Plugins.catalog()
    selected = Application.fetch_env!(:goodbase, :selected_workloads)
    supervisor = Process.whereis(GoodBase.Supervisor)
    TestEnv.put_env_on_exit(:goodbase, :extra_plugins, native: @record)
    TestEnv.put_env_on_exit(:goodbase, :workload_selector, "unknown")

    assert_raise ArgumentError, ~r/GOODBASE_WORKLOADS/, fn ->
      GoodBase.Application.start(:normal, [])
    end

    assert_received :registrations
    refute_received :registrations
    assert Plugins.catalog() == old
    assert Application.fetch_env!(:goodbase, :selected_workloads) == selected
    assert Process.whereis(GoodBase.Supervisor) == supervisor
  end

  test "post-compile, OpenAPI and boot resolve identical registrations once per candidate" do
    consumers()
    Process.put(Plugin, [Plugin.examples().browser_router])

    TestEnv.put_env_on_exit(:goodbase, :extra_plugins,
      native: Map.put(@record, :allowed_kinds, [:browser_router])
    )

    check = Check.catalog!()

    for c <- [
          check,
          Plugins.candidate(),
          GoodBase.Hooks.build_runtime!().plugins
        ] do
      assert_received :registrations
      assert Catalog.public(c) == Catalog.public(check)
      assert [row] = Registration.list(c, :browser_router)
      assert Registration.public(row) == hd(hd(Catalog.public(c))["registrations"])
    end

    refute_received :registrations
  end

  def services, do: ["native.notify"]
  def call(_, _, _, _), do: {:error, :unavailable}
  def extensions, do: Process.get(:native_extensions, %{})

  test "one host supports both modes without borrowing another plugin's capability" do
    consumers()
    e = Plugin.examples()
    a = Map.merge(@record, %{allowed_kinds: [:browser_router], activation: :account})

    b =
      Map.merge(@record, %{
        entry: AcmeNative.Second,
        id: "acme.second",
        activation: :installation,
        allowed_kinds: [:api_router]
      })

    Process.put(Plugin, [e.browser_router])
    Process.put(AcmeNative.Second, [e.api_router])
    assert_raise ArgumentError, ~r/capability/, fn -> build([b, a]) end
    Process.put(AcmeNative.Second, [%{e.api_router | owns: true}])
    entries = Installed.build!(build([b, a]))
    assert entries[a.id].activation == :account
    assert entries[b.id].activation == :installation
  end

  test "service requests require explicit grants and change the contract" do
    consumers()
    empty = build([@record]).by_id[@record.id].contract_id
    Process.put(:native_services, services())
    Process.put(Plugin, [Plugin.examples().services])
    r = Map.merge(@record, %{allowed_kinds: [:services], grants: services()})
    assert_raise ArgumentError, ~r/grants/, fn -> build([r]) end
    c = build([Map.put(r, :adapter, __MODULE__)])
    refute c.by_id[@record.id].contract_id == empty
    assert [%{options: %{ids: ["native.notify"]}}] = Registration.list(c, :services)
  end

  test "rejects missing operation providers and private values in public schema declarations" do
    consumers()

    Process.put(:native_extensions, %{
      workers: [
        %{"id" => "read", "provider" => "other.plugin", "interval" => 10, "timeout" => 10}
      ]
    })

    Process.put(Plugin, [Plugin.examples().api_router])
    r = Map.merge(@record, %{allowed_kinds: [:api_router], adapter: __MODULE__})
    assert_raise ArgumentError, ~r/unavailable/, fn -> build([r]) end
    row = Plugin.examples().settings
    row = put_in(row.options.fields["active"]["credential"], "private")
    assert_raise ArgumentError, ~r/settings/, fn -> native([row]) end
  end

  def workloads do
    send(self(), :workloads)
    [:goodbase]
  end

  test "candidate workload reads do not rediscover sources" do
    TestEnv.put_env_on_exit(:goodbase, :extra_workloads, goodbase: __MODULE__)
    c = Plugins.candidate()
    assert_received :workloads
    assert [:goodbase] == Workloads.Catalog.list(c)
    refute_received :workloads
  end

  defmodule ContributedFeature do
    def name, do: "Contributed"
    def key, do: "contributed"

    def permissions,
      do: [
        %GoodBase.Authorization.Permission{
          name: "contributed:view",
          description: "Contributed view",
          default_roles: []
        }
      ]
  end

  defmodule ContributedProvider do
    @behaviour GoodBase.Hooks.Provider

    def handlers do
      [
        %GoodBase.Hooks.Handler{
          id: "contributed.auth",
          key: "authorization.features",
          version: 1,
          kind: :contribute,
          callback: __MODULE__
        }
      ]
    end

    def call(_inv, _data), do: {:ok, [%{"id" => "contributed"}]}
  end

  defmodule ContributedTools do
    use GoodBase.MCP.Tools
    alias GoodBase.MCP.Result
    access "contributed_read", scope: :read, permission: "contributed:view"

    tool "contributed_read", "Contributed read" do
      run(fn _, state -> {:ok, Result.ok(%{}), state} end)
    end
  end

  test "plugin catalog validators see CatalogContributions during boot and candidate discovery" do
    :ok = Application.unload(:acme_native)

    :ok =
      :application.load(
        {:application, :acme_native,
         [vsn: ~c"1.0.0", modules: [Plugin, AcmeNative.Second, ContributedTools]]}
      )

    TestEnv.put_env_on_exit(:goodbase, GoodBase.CatalogContributions,
      entries: %{"authorization.features" => %{"contributed" => ContributedFeature}}
    )

    TestEnv.put_env_on_exit(:goodbase, :extra_hook_providers, contributed: ContributedProvider)

    Process.put(Plugin, [
      %{
        kind: :mcp_component,
        key: "tools",
        capability: "read",
        owns: true,
        options: %{module: ContributedTools}
      }
    ])

    record = Map.put(@record, :allowed_kinds, [:mcp_component])

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [record],
      registration_validators: [mcp_component: GoodBase.DomainExtensions]
    )

    old = GoodBase.Hooks.runtime()
    on_exit(fn -> :persistent_term.put(GoodBase.Hooks, old) end)

    assert :ok = GoodBase.Hooks.validate!()
    assert %Catalog{} = Plugins.candidate()
    assert :ok = GoodBase.CatalogContributions.with_installation!(fn -> :ok end)
  end
end
