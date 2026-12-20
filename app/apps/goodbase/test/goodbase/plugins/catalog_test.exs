defmodule GoodBase.Plugins.CatalogTest do
  use ExUnit.Case, async: false
  alias GoodBase.{Hooks, HooksFixtures, Plugins, TestEnv}
  alias GoodBase.Hooks.{Dispatcher, Runtime}
  alias GoodBase.HooksFixtures.{FakeActivation, RecordingDelivery}
  alias GoodBase.Plugins.Catalog
  alias __MODULE__.{A, B, C, D}

  for entry <- [A, B, C, D] do
    defmodule entry do
      def manifest do
        send(self(), {:read, __MODULE__})
        if Process.get(:fail_manifest), do: raise("sensitive")
        Process.get(__MODULE__)
      end

      def handle(id, context, data, service),
        do: Process.get(:implementation).(id, context, data, service)
    end
  end

  def services, do: ["test.service"]
  def contract_version, do: Process.get(:callback_version, 1)
  def call(_, "charge", _, _), do: GoodBase.Repo.rollback(:explicit)
  def call(_, _, _, _), do: :ok
  def extensions, do: Process.get(:extensions, %{})
  def validate!(_, value), do: value

  setup do
    :ok =
      :application.load({:application, :catalog_fixture, [vsn: ~c"1.0.0", modules: [A, B, C, D]]})

    on_exit(fn -> Application.unload(:catalog_fixture) end)
    :ok
  end

  defp record(entry, id, deps \\ []) do
    requires = Enum.map(deps, &%{"id" => &1, "version" => "~> 1.0"})

    Process.put(entry, %{
      "format" => 1,
      "id" => id,
      "version" => "1.0.0",
      "host_api" => "~> 1.0",
      "requires" => requires,
      "handlers" => [],
      "services" => [],
      "schema" => nil
    })

    %{
      activation: :installation,
      id: id,
      app: :catalog_fixture,
      entry: entry,
      adapter: __MODULE__,
      grants: []
    }
  end

  defp build(records),
    do: Catalog.build!(records, Hooks.Catalog.build!(sources: [HooksFixtures.CommerceSource]))

  test "suppressed and unlisted libraries are untouched" do
    TestEnv.put_env_on_exit(:goodbase, :extra_plugins, fixture: false)
    assert {_, %{order: []}, _} = Plugins.prepare!(sources: [])
    assert :error = Catalog.fetch(build([]), "unknown.id")
    refute_received {:read, _}
  end

  test "diamond ordering and reverse edges are deterministic with cycle paths" do
    a = record(A, "x.a")
    b = record(B, "x.b", ["x.a"])
    c = record(C, "x.c", ["x.a"])
    d = record(D, "x.d", ["x.c", "x.b"])
    catalog = build([d, c, a, b])
    assert catalog.order == ~w(x.a x.b x.c x.d)
    assert catalog.dependents["x.a"] == ~w(x.b x.c)
    assert catalog.requires["x.d"] == ~w(x.b x.c)
    assert_raise ArgumentError, ~r/x.b.requires -> x.a/, fn -> build([b]) end

    assert_raise ArgumentError, ~r/x.a -> x.d -> x.b -> x.a/, fn ->
      build([record(A, "x.a", ["x.d"]), b, c, d])
    end
  end

  test "closed manifest, identity, exports and host permissions fail before publication" do
    r = record(A, "x.a")
    old = Plugins.catalog()

    for bad <- [
          [r, r],
          [%{r | entry: String}],
          [%{r | app: :goodbase}],
          [%{r | adapter: String}],
          [%{r | grants: ["test.service"]}]
        ] do
      assert_raise ArgumentError, fn -> build(bad) end
    end

    m = Process.get(A)

    h = %{
      "kind" => "filter",
      "id" => "discount",
      "key" => "commerce.cart.total",
      "fields" => ["total_cents"],
      "contract" => 1
    }

    for patch <- [
          %{"format" => 2},
          %{"host_api" => "> 2.0.0"},
          %{"version" => "1.1.0"},
          %{"bad" => true},
          %{"services" => ["test.service"]},
          %{"handlers" => [h, h]},
          %{"handlers" => [%{h | "key" => "other.key"}]},
          %{"handlers" => [%{h | "fields" => ["subtotal_cents"]}]},
          %{"handlers" => [Map.put(h, "priority", :first)]}
        ] do
      Process.put(A, Map.merge(m, patch))
      assert_raise ArgumentError, fn -> build([r]) end
    end

    TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [r])
    assert_raise ArgumentError, fn -> Hooks.validate!() end
    assert Plugins.catalog() == old
  end

  test "manifest exceptions have a safe path" do
    Process.put(:fail_manifest, true)

    assert_raise ArgumentError, "x.a.manifest callback failed", fn ->
      build([record(A, "x.a")])
    end
  end

  test "source extensions precede admission and filters cannot use services or exceed their fields" do
    old = :persistent_term.get(Hooks)
    on_exit(fn -> :persistent_term.put(Hooks, old) end)
    r = Map.merge(record(A, "x.a"), %{activation: :account, grants: ["test.service"]})

    h = %{
      "id" => "price",
      "key" => "commerce.cart.total",
      "kind" => "filter",
      "contract" => 1,
      "fields" => ["total_cents"]
    }

    Process.put(A, Map.merge(Process.get(A), %{"services" => r.grants, "handlers" => [h]}))
    Process.put(:extensions, %{sources: [HooksFixtures.CommerceSource]})
    TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [r])

    TestEnv.put_env_on_exit(:goodbase, Hooks,
      activation: {FakeActivation, self()},
      delivery: {RecordingDelivery, self()}
    )

    Hooks.validate!()
    c = HooksFixtures.account()
    FakeActivation.enable(c.account_id, r.id, ["price"])
    data = %{"subtotal_cents" => 10, "total_cents" => 10}
    filter = fn -> Hooks.filter(c, h["key"], data) end

    Process.put(:implementation, fn "price", ctx, _, service ->
      send(self(), {:service, ctx, service.("test.service", %{})})
      {:ok, %{"subtotal_cents" => 1}}
    end)

    assert {:error, %{reason: :invalid_patch}} = filter.()
    assert_received {:service, ctx, {:error, :forbidden}}
    assert ctx["account_id"] == c.account_id
    refute Map.has_key?(ctx, "scope")
    Process.put(:implementation, fn _, _, _, _ -> raise "sensitive" end)
    assert {:error, %{reason: :plugin_failed}} = filter.()
    Process.put(:implementation, fn _, _, _, _ -> :malformed end)
    assert {:error, %{reason: :invalid_return}} = filter.()
  end

  defp isolated_runtime(kind, key, id, source) do
    r = Map.merge(record(A, "x.a"), %{activation: :account, grants: ["test.service"]})
    handler = %{"id" => id, "kind" => kind, "key" => key, "contract" => 1}
    Process.put(A, Map.merge(Process.get(A), %{"handlers" => [handler], "services" => r.grants}))
    index = Hooks.Catalog.index!([source])
    catalog = Catalog.build!([r], index)

    runtime =
      Runtime.build!(
        [
          activation: {FakeActivation, self()},
          delivery: {RecordingDelivery, self()},
          admission: {Plugins, catalog}
        ],
        index
      )

    ctx = HooksFixtures.account()
    FakeActivation.enable(ctx.account_id, r.id, [id])
    {runtime, ctx}
  end

  test "selected observers get only their runtime's grants, on the caller, until return" do
    GoodBase.DataCase.setup_sandbox(%{async: false})
    key = "accounts.settings.updated"
    {rt, ctx} = isolated_runtime("live", key, "alert", HooksFixtures.Settings)

    Process.put(:implementation, fn _, _, _, service ->
      from_task = Task.async(fn -> service.("test.service", %{}) end) |> Task.await()
      send(self(), {:services, service, service.("unknown", %{}), from_task})
      service.("test.service", %{})
    end)

    assert {:ok, :ok} =
             GoodBase.Repo.transact(fn ->
               {:ok, Dispatcher.emit(rt, ctx, key, %{"time_zone" => "UTC"})}
             end)

    assert [:ok] = RecordingDelivery.drain(rt)
    assert_received {:services, service, {:error, :forbidden}, {:error, :forbidden}}
    assert {:error, :forbidden} = service.("test.service", %{})
  end

  test "transactional services can roll back the caller even when a hook result is ignored" do
    GoodBase.DataCase.setup_sandbox(%{async: false})
    {rt, ctx} = isolated_runtime("action", "test.action", "charge", HooksFixtures.Domain)
    Process.put(:implementation, fn _, _, _, service -> service.("test.service", %{}) end)

    assert {:error, :explicit} =
             GoodBase.Repo.transact(fn ->
               Dispatcher.action(rt, ctx, "test.action", %{"n" => 1})
               {:ok, :continued}
             end)
  end

  test "contract pins callback semantics and mappings independently" do
    r = record(A, "x.a")

    handler = %{
      "id" => "observe",
      "kind" => "live",
      "key" => "commerce.order.completed",
      "contract" => 1
    }

    hash = fn h ->
      Process.put(A, Map.put(Process.get(A), "handlers", [h]))
      build([r]).by_id[r.id].contract_id
    end

    old = hash.(handler)
    refute old == hash.(%{handler | "kind" => "durable"})
    Process.put(:callback_version, 2)
    refute old == hash.(handler)
  end

  test "handler-only activation rejects extensions without a host catalog before publication" do
    old = Hooks.runtime()
    Process.put(:extensions, %{workers: [%{"id" => "sync"}]})

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [record(A, "x.a")],
      validators: [workers: __MODULE__]
    )

    assert_raise ArgumentError, ~r/x.a extensions require a configured activation catalog/, fn ->
      Hooks.validate!()
    end

    assert Hooks.runtime() == old
  end

  test "contract hashes normalize maps and bind worker permissions" do
    TestEnv.put_env_on_exit(:goodbase, Plugins, validators: [workers: __MODULE__])
    r = record(A, "x.a")

    hash = fn permission ->
      Process.put(:extensions, %{workers: [%{"id" => "sync", "permission" => permission}]})
      build([r]).by_id[r.id].contract_id
    end

    refute hash.("read") == hash.("write")

    assert Catalog.digest(%{"b" => [%{"z" => 1, "a" => true}], "a" => 2}) ==
             "9451622d37ed2d4e3fc2c2f3b1e9fb32be77f891ab43cdda1dc573bad0fa132f"
  end

  defmodule ReceiverValidator do
    def validate!(_, declarations) do
      Enum.map(declarations, fn d ->
        %{"id" => d.id, "version" => d.version, "key" => "fixture_" <> d.id, "scope" => "account"}
      end)
    end

    def validate_candidate!(candidate), do: send(self(), {:validated, candidate.order})
  end

  def entries, do: Process.get(:entries)

  test "host controls activation on primary and named admissions and pins it in the digest" do
    r = record(A, "x.a")
    assert_raise ArgumentError, ~r/x.a.activation/, fn -> build([Map.delete(r, :activation)]) end
    installation = build([r]).by_id[r.id]
    assert installation.activation == :installation
    assert installation.public["activation"] == "installation"

    hashes =
      for mode <- [:installation, :account, :managed] do
        build([Map.put(r, :activation, mode)]).by_id[r.id].contract_id
      end

    assert hd(hashes) == installation.contract_id
    assert length(Enum.uniq(hashes)) == 3

    TestEnv.put_env_on_exit(:goodbase, :extra_plugins, named: r)

    assert {_, %{activation: %{"x.a" => %{activation: :installation}}}, _} =
             Plugins.prepare!(sources: [])

    for invalid <- [nil, :other, "account"] do
      assert_raise ArgumentError, ~r/x.a.activation/, fn ->
        build([Map.put(r, :activation, invalid)])
      end
    end
  end

  test "dependencies cannot require a provider with narrower authority" do
    a = record(A, "x.a")
    b = record(B, "x.b", [a.id])

    for {consumer, provider} <- [
          installation: :managed,
          installation: :account,
          managed: :account
        ] do
      assert_raise ArgumentError, ~r/requires -> x.a activation/, fn ->
        build([Map.put(a, :activation, provider), Map.put(b, :activation, consumer)])
      end
    end

    assert build([a, Map.put(b, :activation, :managed)]).order == [a.id, b.id]
  end

  test "receiver declarations are sorted and executable references stay private" do
    r = record(A, "x.a")
    d = %{id: "receive", handler: A, version: 1}
    other = %{d | id: "events", handler: B}
    Process.put(:extensions, %{inbound_webhooks: [d, other]})

    TestEnv.put_env_on_exit(:goodbase, :extra_plugin_validators,
      inbound_webhooks: ReceiverValidator
    )

    TestEnv.put_env_on_exit(:goodbase, Plugins, admitted: [r], validators: [workers: __MODULE__])
    {_, catalog, _} = Plugins.prepare!(sources: [])
    assert_received {:validated, ["x.a"]}
    assert catalog.by_id[r.id].inbound_webhooks == [other, d]
    assert catalog.activation[r.id].capabilities == ["events", "receive"]
    refute Jason.encode!(Catalog.public(catalog)) =~ "CatalogTest"
    Process.put(:extensions, %{inbound_webhooks: [other, d]})
    assert Catalog.public(catalog) == Catalog.public(build([r]))
    Process.put(:extensions, %{inbound_webhooks: [%{d | version: 2}, other]})
    refute catalog.by_id[r.id].contract_id == build([r]).by_id[r.id].contract_id

    Process.put(:extensions, %{inbound_webhooks: [d], workers: [%{"id" => d.id}]})
    assert_raise ArgumentError, ~r/capabilities/, fn -> build([r]) end

    for invalid <- [
          [d | :tail],
          [d, d],
          [%{d | version: 0}],
          [%{d | handler: "module"}],
          [%{d | id: ""}],
          [Map.put(d, :extra, nil)]
        ] do
      Process.put(:extensions, %{inbound_webhooks: invalid})
      assert_raise ArgumentError, fn -> build([r]) end
    end
  end

  test "missing optional validator and incompatible custom catalogs fail before publication" do
    r = record(A, "x.a")
    Process.put(:extensions, %{inbound_webhooks: [%{id: "receive", handler: A, version: 1}]})
    TestEnv.put_env_on_exit(:goodbase, :extra_plugin_validators, [])
    assert_raise ArgumentError, ~r/missing validator/, fn -> build([r]) end

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [r],
      validators: [inbound_webhooks: ReceiverValidator]
    )

    TestEnv.put_env_on_exit(:goodbase, Plugins.Activation, catalog: __MODULE__)
    descriptor = build([r]).by_id[r.id]
    entry = Map.take(descriptor, [:contract_id, :capabilities])

    for bad <- [nil, %{entry | contract_id: ""}, %{entry | capabilities: []}] do
      Process.put(:entries, %{r.id => bad})
      assert_raise ArgumentError, ~r/activation catalog/, fn -> Plugins.prepare!(sources: []) end
    end

    Process.put(:entries, %{r.id => entry})
    assert {_, %{order: ["x.a"]}, _} = Plugins.prepare!(sources: [])
  end
end
