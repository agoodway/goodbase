defmodule GoodBase.Hooks.BootTest do
  use ExUnit.Case, async: false
  alias GoodBase.Accounts.Lifecycle.{Invitation, MemberEvents, Operations}
  alias GoodBase.Accounts.ScopeLoader
  alias GoodBase.Authorization.Policy
  alias GoodBase.{Hooks, TestEnv}
  alias GoodBase.Hooks.Context
  alias GoodBase.HooksFixtures.{Defaults, Domain}
  alias GoodBase.Storage.Lifecycle, as: StorageLifecycle

  setup do
    old = :persistent_term.get(Hooks)
    on_exit(fn -> :persistent_term.put(Hooks, old) end)
    TestEnv.put_env_on_exit(:goodbase, Hooks, [])
    TestEnv.put_env_on_exit(:goodbase, :extra_hook_sources, disabled: false)
    TestEnv.put_env_on_exit(:goodbase, :extra_hook_providers, disabled: false)
    :ok
  end

  defmodule Shop do
    def hooks do
      [
        %Hooks.Definition{
          key: "shop.order.check",
          kind: :check,
          scope: :account,
          version: 1,
          input: %{"total" => :integer},
          consumers: [:rule]
        }
      ]
    end

    def choices do
      handler = %Hooks.Handler{key: "shop.order.check", id: "limit", kind: :check, version: 1}

      [
        %{
          handler: handler,
          configure: ["members:view"],
          inputs: %{},
          fields: %{"total" => %{type: :integer, source: "total", predicate: true}}
        }
      ]
    end
  end

  test "a downstream rule provider boots without a plugin or a previously published catalog" do
    :persistent_term.erase(Hooks)
    TestEnv.put_env_on_exit(:goodbase, Hooks, sources: [Shop], rule_providers: [Shop])
    runtime = Hooks.build_runtime!()
    assert :missing == :persistent_term.get(Hooks, :missing)
    assert runtime.plugins.by_id == %{}
    assert %{action_provider: :host} = runtime.catalog.actions[{"shop.order.check", "limit"}]
    assert :ok = Hooks.validate!()
    assert Map.has_key?(Hooks.RuleEngine.index(), {"shop.order.check", "limit"})
  end

  test "standalone calls validate on first use and cache only a successful snapshot" do
    :persistent_term.erase(Hooks)
    TestEnv.put_env_on_exit(:goodbase, Hooks, providers: [Defaults])
    assert_raise ArgumentError, ~r/unknown key/, fn -> Hooks.list() end
    assert :missing == :persistent_term.get(Hooks, :missing)

    TestEnv.put_env_on_exit(:goodbase, Hooks, sources: [Defaults], providers: [Defaults])
    key = "accounts.create.defaults"

    assert {:ok, %{"time_zone" => "Europe/Paris"}} =
             Hooks.filter(Context.installation!(nil), key, %{"time_zone" => "Etc/UTC"})

    TestEnv.put_env_on_exit(:goodbase, Hooks, [])
    assert {:ok, %{key: ^key}} = Hooks.fetch(key)
    assert :ok = Hooks.validate!()
    assert :error = Hooks.fetch(key)
  end

  test "empty boot, merged roles, downstream invocation and atomic failed replacement" do
    assert :ok = Hooks.validate!()

    assert Hooks.list() ==
             Enum.sort_by(
               Invitation.hooks() ++
                 Operations.hooks() ++
                 MemberEvents.hooks() ++
                 GoodBase.Templates.hooks() ++
                 StorageLifecycle.hooks() ++
                 ScopeLoader.hooks() ++
                 Policy.hooks() ++
                 GoodBase.RateLimit.hooks() ++
                 GoodBase.CatalogContributions.hooks() ++ GoodBase.WebMCP.Hooks.hooks(),
               & &1.key
             )

    TestEnv.put_env_on_exit(:goodbase, Hooks, sources: [Domain])
    TestEnv.put_env_on_exit(:goodbase, :extra_hook_sources, local: [Defaults], disabled: false)
    TestEnv.put_env_on_exit(:goodbase, :extra_hook_providers, local: Defaults)
    assert :ok = Hooks.validate!()
    keys = Enum.map(Hooks.list(), & &1.key)
    assert keys == Enum.sort(keys)
    assert :error = Hooks.fetch("Accounts.create.defaults")
    key = "accounts.create.defaults"
    assert {:ok, %{key: ^key}} = Hooks.fetch(key)
    assert {:ok, [%{id: "defaults"} = summary]} = Hooks.handlers(key)
    refute Map.has_key?(summary, :callback)

    assert {:ok, %{"time_zone" => "Europe/Paris"}} =
             Hooks.filter(Context.installation!(nil), key, %{"time_zone" => "Etc/UTC"})

    TestEnv.put_env_on_exit(:goodbase, Hooks, sources: [Defaults])
    assert_raise ArgumentError, fn -> Hooks.validate!() end
    assert Enum.map(Hooks.list(), & &1.key) == keys
  end
end

defmodule GoodBase.Hooks.CatalogTest do
  use ExUnit.Case, async: true
  alias GoodBase.Hooks.{Catalog, Runtime}

  alias GoodBase.HooksFixtures.{
    CommerceSource,
    Defaults,
    Domain,
    FakeAdmission,
    RecordingDelivery
  }

  test "rejects bad definitions before matching consumers" do
    [d] = Defaults.hooks()

    for bad <- [
          [d, d],
          [%{d | key: "single"}],
          [%{d | key: "bad.Key"}],
          [%{d | version: 0}],
          [%{d | consumers: []}],
          [%{d | consumers: [:host, :plugin]}],
          [%{d | consumers: [:host, :host]}],
          [%{d | input: %{"scope" => :string}}],
          [%{d | input: %{"time_zone" => :float}}],
          [%{d | output: %{}}],
          [%{d | writable: []}],
          [%{d | writable: ["time_zone", "time_zone"]}],
          [%{d | delivery: [:live]}],
          [:bad]
        ] do
      Process.put(:definitions, bad)
      assert_raise ArgumentError, fn -> Catalog.build!(sources: [Domain]) end
    end
  end

  test "rejects mismatched handlers and duplicate or overlapping identities" do
    h = Domain.handler(:resolve, "one")

    for list <- [
          [h, h],
          [h, %{h | id: "two"}],
          [%{h | version: 2}],
          [%{h | callback: Domain}],
          [%{h | mode: :sync}],
          [%{h | id: "Bad"}],
          [%{h | owner: {:plugin, "fake"}}],
          [%{h | key: "missing.key"}],
          [%{h | priority: 1.0}],
          [
            %{Domain.handler(:check, "bridge") | legacy: [{Defaults, :call}]},
            %{Domain.handler(:check, "alias") | callback: Defaults}
          ]
        ] do
      Process.put(:handlers, list)
      assert_raise ArgumentError, fn -> Catalog.build!(sources: [Domain], providers: [Domain]) end
    end
  end

  test "emit bridges cannot overlap explicit observer callbacks in either order" do
    alias GoodBase.HooksFixtures.{Loyalty, Settings}
    bridge = %{Domain.handler(:emit, "bridge") | callback: Loyalty, legacy: [{Settings, :handle}]}
    direct = %{Domain.handler(:emit, "direct") | callback: Settings}

    for handlers <- [[bridge, direct], [direct, bridge]] do
      Process.put(:handlers, handlers)

      assert_raise ArgumentError, ~r/overlapping legacy callback/, fn ->
        Catalog.build!(sources: [Domain], providers: [Domain])
      end
    end
  end

  test "validates exports and required ports" do
    for opts <- [
          [sources: [Enum]],
          [providers: [Defaults]],
          [sources: [CommerceSource]],
          [activation: {Enum, nil}],
          [
            sources: [CommerceSource],
            delivery: {RecordingDelivery, self()},
            admission: {FakeAdmission, :loyalty}
          ]
        ] do
      assert_raise ArgumentError, fn -> Runtime.build!(opts) end
    end
  end
end
