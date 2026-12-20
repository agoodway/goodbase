defmodule GoodBase.CatalogAdoptionTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.{
    Authorization,
    CatalogContributions,
    FeatureFlags,
    Hooks,
    Notifications,
    Settings,
    Storage,
    Templates,
    TestEnv,
    Views
  }

  alias GoodBase.Authorization.{Catalog, Features, Permission, Role}
  alias GoodBase.Hooks.{Context, Dispatcher, Handler, Runtime}
  alias GoodBase.Plugins.Activation

  defmodule Orders do
    alias GoodBase.Templates.Kinds.SMS
    use GoodBase.Views.Page

    def tools,
      do: [
        %{
          name: "orders.list",
          description: "List orders",
          permission: permission(),
          read_only: true,
          input_schema: %{
            "type" => "object",
            "properties" => %{},
            "additionalProperties" => false
          }
        }
      ]

    def call("orders.list", _, _), do: {:ok, %{}}
    def key, do: "orders"
    def name, do: "Orders"
    def login_path, do: "/login/orders"
    def groups, do: [%FeatureFlags.Group{key: "orders", label: name(), match: fn _ -> true end}]
    def order_caps(text), do: String.upcase(text)
    def permission, do: "orders:view"

    def permissions,
      do: [%Permission{name: permission(), description: name(), default_roles: [:reader]}]

    def filters, do: []
    def columns, do: ["id"]
    def default_columns, do: columns()
    def sorts, do: ["id.asc"]
    def flags, do: [%FeatureFlags.Definition{name: "orders"}]

    def settings,
      do: [
        %Settings.Setting{key: "orders:enabled", label: name(), type: :boolean, default: false}
      ]

    def visibility, do: :private
    def read_permission, do: permission()
    def store(_), do: :ok
    def render(_, _), do: :ok

    def kinds,
      do: [
        %Notifications.Kind{
          name: "orders:new",
          label: name(),
          description: name(),
          permission: permission(),
          defaults: %{in_app: :off, email: :off, push: :immediate}
        }
      ]

    def label, do: name()
    def plural_label, do: name()
    def parts(t), do: SMS.parts(t)

    def templates,
      do: [
        %Templates.Template{
          key: "orders:new",
          kind: key(),
          label: name(),
          description: name(),
          defaults: %{body: "New order"}
        }
      ]
  end

  defmodule Push do
    def key, do: :push
    def label, do: "Push"
    def allowed_deliveries, do: [:immediate, :off]
    def deliver(_, _, _, _), do: :ok
  end

  defmodule Legacy do
    def key, do: "legacy"
    def name, do: "Legacy"
    def flags, do: []
    def templates, do: []
  end

  defmodule OtherOrders do
    def key, do: "orders"
  end

  @behaviour Hooks.Provider
  @behaviour Hooks.Callback
  @impl true
  def handlers do
    send(self(), :handlers_requested)
    entries = Application.fetch_env!(:goodbase, CatalogContributions)[:entries]
    registrations = for {key, values} <- entries, {id, _} <- values, do: {key, id, 10}

    for {key, id, priority} <- Process.get(:handlers, registrations) do
      %Handler{
        key: key,
        id: id,
        priority: priority,
        legacy: Process.get(:legacy, []),
        version: 1,
        kind: :contribute,
        callback: __MODULE__
      }
    end
  end

  @impl true
  def call(%{context: %Context{scope: nil, account_id: nil}, key: key, handler_id: id}, input)
      when input == %{} do
    send(self(), {:called, key, id})
    Process.get(:reply, {:ok, [%{"id" => id}]})
  end

  defp runtime(entries) do
    TestEnv.put_env_on_exit(:goodbase, CatalogContributions, entries: entries)

    Runtime.build!(
      sources: [CatalogContributions],
      providers: [__MODULE__],
      activation: {Activation, nil}
    )
  end

  defp with_entries(entries, fun) do
    snapshot = entries |> runtime() |> CatalogContributions.collect!()
    CatalogContributions.with_snapshot(snapshot, fun)
  end

  defp registrations do
    Map.new(CatalogContributions.hooks(), fn hook ->
      value =
        case hook.key do
          "notifications.channels" ->
            Push

          "authorization.default_roles" ->
            %{key: :reader, name: "Reader", permissions: ["members:invite"]}

          _ ->
            Orders
        end

      {hook.key, %{"orders" => value}}
    end)
  end

  test "installation entries reach domain validators, lookups and only new role seeds" do
    old = account_fixture()
    baseline = Catalog.features()
    assert [Features.Plugins, Features.Plugin, Features.Hooks] == Enum.slice(baseline, 6, 3)

    for name <- ~w(plugins:view plugins:manage hooks:manage_rules),
        do: assert(Catalog.fetch!(name) == name)

    with_entries(registrations(), fn ->
      for catalog <- [
            Catalog,
            Notifications.Catalog,
            Templates.Catalog,
            Settings.Catalog,
            FeatureFlags.Catalog,
            FeatureFlags.GroupCatalog,
            GoodBase.Auth.Catalog,
            Storage.Catalog,
            Views.Catalog,
            GoodBase.WebMCP.Registry
          ] do
        assert :ok = catalog.validate!()
      end

      assert {:ok, Orders} = GoodBase.Auth.Catalog.fetch("orders")
      assert {:ok, %{label: "Orders"}} = FeatureFlags.GroupCatalog.fetch("orders")

      assert {:ok, "ORDER"} =
               Templates.Liquid.render("{{ value | order_caps }}", %{"value" => "order"},
                 strict: true
               )

      assert Catalog.features() == baseline ++ [Orders]
      assert "orders:view" == Catalog.fetch!("orders:view")
      assert Notifications.Catalog.source_for("orders:new") == Orders
      assert Notifications.Catalog.adapter(:push) == Push
      assert {:ok, Orders} = Templates.Catalog.fetch_kind("orders")
      assert {:ok, %{kind: "orders"}} = Templates.Catalog.fetch("orders:new")
      assert {:ok, Orders, _} = Settings.Catalog.fetch_with_source("orders:enabled")
      assert {:ok, %{source: "Orders"}} = FeatureFlags.Catalog.fetch(:orders)
      assert {:ok, Orders} = Storage.Catalog.fetch("orders")
      assert {:ok, Orders} = Views.Catalog.fetch("orders")

      refute Authorization.template_role(old.id, "reader")
      role = Authorization.template_role(account_fixture().id, "reader")

      assert Enum.sort(Role.permission_names(Repo.preload(role, :role_permissions))) ==
               ~w(members:invite orders:view)

      for {key, _} <- registrations() do
        assert_received {:called, ^key, "orders"}
        refute_received {:called, ^key, _}
      end
    end)

    assert Catalog.features() == baseline
  end

  test "named and configured lists precede hook priority order and disabled slots stay absent" do
    key = "feature_flags.sources"

    TestEnv.put_env_on_exit(:goodbase, :extra_feature_flag_sources,
      first: Legacy,
      off: false,
      missing: nil
    )

    TestEnv.put_env_on_exit(:goodbase, FeatureFlags, sources: [OtherOrders])
    assert FeatureFlags.Catalog.sources() == [Legacy, OtherOrders]
    runtime(%{key => %{"later" => Orders, "early" => Push}})
    Process.put(:handlers, [{key, "later", 10}, {key, "early", -1}])
    index = Hooks.Catalog.index!([CatalogContributions])
    snapshot = CatalogContributions.collect!([providers: [__MODULE__]], index)

    CatalogContributions.with_snapshot(snapshot, fn ->
      assert FeatureFlags.Catalog.sources() == [Legacy, OtherOrders, Push, Orders]

      assert_raise ArgumentError,
                   ~r/contribution .*Orders overlaps legacy slot 1 .*OtherOrders/,
                   &FeatureFlags.Catalog.validate!/0
    end)
  end

  test "a contributed seed cannot replace a configured role" do
    TestEnv.put_env_on_exit(:goodbase, :extra_default_roles,
      reader: %{key: :reader, name: "Existing"}
    )

    assert_raise ArgumentError,
                 ~r/duplicate default role :reader .*contribution and legacy slot 0/,
                 fn ->
                   with_entries(registrations(), &Catalog.validate!/0)
                 end
  end

  test "legacy bridges conflict only at the same domain callback" do
    TestEnv.put_env_on_exit(:goodbase, FeatureFlags, sources: [Legacy])
    entries = %{"feature_flags.sources" => %{"orders" => Orders}}
    Process.put(:legacy, [{Legacy, :templates}])
    with_entries(entries, fn -> assert :ok = FeatureFlags.Catalog.validate!() end)
    Process.put(:legacy, [{Legacy, :flags}])

    assert_raise ArgumentError, ~r/orders overlaps legacy slot .*Legacy.flags\/0/, fn ->
      with_entries(entries, &FeatureFlags.Catalog.validate!/0)
    end
  end

  test "legacy email sources deduplicate only within legacy registration" do
    TestEnv.put_env_on_exit(:goodbase, :extra_email_template_sources,
      old: [Legacy],
      removed: false
    )

    TestEnv.put_env_on_exit(:goodbase, Templates, sources: [Legacy])
    assert Enum.count(Templates.Catalog.sources(), &(&1 == Legacy)) == 1
    assert :ok = Templates.Catalog.validate!()

    with_entries(%{"templates.sources" => %{"legacy" => Legacy}}, fn ->
      assert_raise ArgumentError,
                   ~r/templates.sources .* overlaps legacy slot/,
                   &Templates.Catalog.validate!/0
    end)
  end

  test "built-ins, reserved roles and invalid modules retain domain diagnostics" do
    for {key, value, check, error} <- [
          {"authorization.features", Features.Plugin, &Catalog.validate!/0,
           ~r/upstream features/},
          {"authorization.default_roles", %{key: :owner, name: "Reader"}, &Catalog.validate!/0,
           ~r/duplicate default role/},
          {"notifications.sources", Notifications.Sources.Members,
           &Notifications.Catalog.validate!/0, ~r/upstream notification/},
          {"templates.kinds", Templates.Kinds.Email, &Templates.Catalog.validate!/0,
           ~r/upstream template/},
          {"settings.sources", Legacy, &Settings.Catalog.validate!/0,
           ~r/not a GoodBase.Settings.Source/},
          {"storage.uploaders", Storage.Uploaders.General, &Storage.Catalog.validate!/0,
           ~r/upstream storage/},
          {"views.pages", Views.Pages.Members, &Views.Catalog.validate!/0, ~r/upstream view/}
        ] do
      with_entries(%{key => %{"bad" => value}}, fn -> assert_raise ArgumentError, error, check end)
    end
  end

  test "bad outputs and unknown IDs abort collection without falling back" do
    rt = runtime(%{"views.pages" => %{"orders" => Orders}})

    for {reply, reason} <- [
          {{:ok, [%{"id" => Orders}]}, ~r/invalid_return/},
          {{:ok, [%{"id" => "missing"}]}, ~r/unknown views.pages/},
          {{:ok, [%{"id" => "orders"}, %{"id" => "orders"}]}, ~r/duplicate views.pages/},
          {{:error, :no}, ~r/rejected/}
        ] do
      Process.put(:reply, reply)
      assert_raise ArgumentError, reason, fn -> CatalogContributions.collect!(rt) end
    end
  end

  test "a failed validation restores the outer installation in the caller" do
    with_entries(registrations(), fn ->
      before = Catalog.names()
      assert "orders:view" in before

      assert_raise ArgumentError, ~r/upstream features/, fn ->
        with_entries(
          %{"authorization.features" => %{"bad" => Features.Hooks}},
          &Catalog.validate!/0
        )
      end

      assert Catalog.names() == before
    end)
  end

  defmodule OrderRules do
    def hooks do
      [
        %Hooks.Definition{
          key: "orders.check",
          version: 1,
          kind: :check,
          scope: :account,
          consumers: [:rule],
          input: %{}
        }
      ]
    end

    def choices do
      handler = %Handler{key: "orders.check", id: "review", kind: :check, version: 1}
      [%{handler: handler, configure: ["orders:view"], inputs: %{}, fields: %{}}]
    end
  end

  test "boot validates rules against contributed permissions and publishes only a complete catalog" do
    previous = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, previous) end)
    TestEnv.put_env_on_exit(:goodbase, CatalogContributions, entries: registrations())

    TestEnv.put_env_on_exit(:goodbase, Hooks,
      sources: [OrderRules],
      providers: [__MODULE__],
      rule_providers: [OrderRules]
    )

    assert :ok = Hooks.validate!()
    assert_received :handlers_requested
    refute_received :handlers_requested
    assert "orders:view" == Catalog.fetch!("orders:view")
    assert Map.has_key?(Hooks.RuleEngine.index(), {"orders.check", "review"})

    published = Hooks.runtime()
    Process.put(:handlers, [])
    assert_raise ArgumentError, ~r/orders:view/, &Hooks.validate!/0
    assert Hooks.runtime() == published
    assert "orders:view" == Catalog.fetch!("orders:view")
  end

  test "cold release tasks can seed roles without publishing or recursively looking up hooks" do
    runtime(registrations())

    for {key, mod} <- [extra_hook_sources: CatalogContributions, extra_hook_providers: __MODULE__] do
      TestEnv.put_env_on_exit(:goodbase, key, Application.get_env(:goodbase, key, []))
      unless mod in Hooks.sources(), do: TestEnv.merge_keyword_env(:goodbase, key, orders: mod)
    end

    account = Repo.insert!(%GoodBase.Accounts.Account{name: "Cold", slug: "cold-catalog"})
    previous = Hooks.runtime()

    try do
      :persistent_term.erase(Hooks)
      assert "plugins:view" == Catalog.fetch!("plugins:view")

      CatalogContributions.with_installation!(fn ->
        assert "orders:view" == Catalog.fetch!("orders:view")
        assert {:ok, _} = Authorization.seed_roles(account)
        assert Authorization.template_role(account.id, "reader")
      end)

      migration =
        Task.async(fn ->
          CatalogContributions.with_installation!(fn ->
            Authorization.grant_to_template_roles(:member, ["orders:view"])
          end)
        end)

      assert :ok = Task.await(migration)
      member = Authorization.template_role(account.id, "member")
      assert "orders:view" in Role.permission_names(Repo.preload(member, :role_permissions))
      assert :absent == :persistent_term.get(Hooks, :absent)
      refute "orders:view" in Catalog.names()
    after
      :persistent_term.put(Hooks, previous)
    end
  end

  defmodule Installation do
    @behaviour GoodBase.Plugins.ActivationCatalog
    def entries do
      %{
        "shop" => %{
          contract_id: "v1",
          settings_version: 1,
          settings: %{},
          secret_slots: %{},
          dependencies: %{},
          overrides: %{},
          capabilities: ["orders"],
          live: [],
          workers: %{},
          grants: %{}
        }
      }
    end

    def ready?(_, _), do: true
  end

  test "account activation cannot change the published installation or dispatch its handlers" do
    TestEnv.put_env_on_exit(:goodbase, Activation, catalog: Installation)
    previous = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, previous) end)
    rt = runtime(registrations())
    snapshot = CatalogContributions.collect!(rt)
    :persistent_term.put(Hooks, Map.put(previous, :catalog_contributions, snapshot))
    %{account: account, user: user} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    baseline = Catalog.names()
    assert "orders:view" in baseline

    attrs = %{
      contract_id: "v1",
      settings_version: 1,
      settings: %{},
      capabilities: ["orders"],
      secret_refs: %{}
    }

    assert {:error, :rollback} =
             Repo.transact(fn ->
               assert {:ok, %{status: :ready}} = Activation.enable(scope, "shop", attrs, 0)

               assert {:error, %{code: :invalid_context}} =
                        Dispatcher.contribute(
                          rt,
                          Context.account!(scope),
                          "authorization.features",
                          %{}
                        )

               assert Catalog.names() == baseline
               assert {:ok, %{status: :disabled}} = Activation.disable(scope, "shop", 1)
               assert Catalog.names() == baseline
               {:error, :rollback}
             end)

    assert Catalog.names() == baseline
    assert_received {:called, "authorization.features", "orders"}
    refute_received {:called, "authorization.features", _}
  end
end
