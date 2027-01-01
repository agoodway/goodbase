defmodule GoodBase.Features.CatalogTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias GoodBase.{Features, Hooks, Plugins, TestEnv}
  alias GoodBase.Features.Catalog

  defmodule Orders do
    @behaviour GoodBase.Features.Source
    @impl true
    def feature do
      Process.get(__MODULE__) ||
        %{
          id: "orders",
          units: [
            %{
              id: "orders.checkout",
              name: "Place an order",
              operations: [{"orders.checkout", 2}, "orders.price"],
              routes: ["/dashboard/accounts/:account_slug/checkout"],
              outcomes: %{success: "the order belongs to the account"}
            },
            %{
              id: "orders.api",
              name: "Create an order through the API",
              operations: [{"orders.checkout", 2}],
              outcomes: %{rejected: "the account's orders are unchanged"}
            }
          ]
        }
    end
  end

  defmodule Exports do
    @behaviour GoodBase.Features.Source
    @impl true
    def feature do
      %{
        id: "exports",
        units: [
          %{
            id: "exports.nightly",
            name: "Export orders every night",
            operations: ["exports.run"],
            outcomes: %{accepted: "the export is queued"}
          }
        ]
      }
    end
  end

  defmodule Plugin do
    def manifest do
      %{
        "format" => 1,
        "id" => "acme.features",
        "version" => "1.0.0",
        "host_api" => "~> 1.0",
        "requires" => [],
        "handlers" => [],
        "services" => [],
        "schema" => nil
      }
    end

    def handle(_, _, _, _), do: {:error, :unavailable}
    def registrations, do: Process.get(__MODULE__, [])

    defmodule Source do
      @behaviour GoodBase.Features.Source
      @impl true
      def feature do
        %{
          id: "acme.features.invoices",
          units: [
            %{
              id: "acme.features.invoices.send",
              name: "Send an invoice",
              operations: ["invoices.send"],
              entrypoints: [{AcmeWeb.InvoiceLive, "send"}],
              outcomes: %{success: "the customer has the invoice"}
            }
          ]
        }
      end
    end
  end

  defmodule Lazy do
    def feature, do: Process.get(GoodBase.Features.CatalogTest.Raises).()
  end

  defmodule Raises do
    def feature, do: raise("no repo")
  end

  @base %{
    id: "orders.checkout",
    name: "Place an order",
    operations: ["orders.checkout"],
    outcomes: %{success: "the order belongs to the account"}
  }

  defp unit(overrides), do: Map.merge(@base, overrides)

  defp product, do: [{"config :goodbase, :extra_feature_sources, my_app:", Orders}]

  # Upstream's configured sources without a product's, whose IDs could match
  # these fixtures'.
  defp upstream_sources do
    unless Code.ensure_loaded?(GoodBase.UmbrellaApps),
      do: Code.require_file("../../../../../umbrella_apps.exs", __DIR__)

    :goodbase
    |> Application.get_env(:extra_feature_sources, [])
    |> Keyword.take(GoodBase.UmbrellaApps.upstream_apps())
  end

  defp both(feature, opts \\ []) do
    Process.put(Orders, feature)
    sources = Keyword.get(opts, :sources, product())
    opts = Keyword.put(opts, :sources, sources)

    error = assert_raise ArgumentError, fn -> Catalog.build([strict: true] ++ opts) end

    {catalog, log} =
      with_log(fn -> Catalog.build([strict: false] ++ opts) end)

    {error.message, catalog, log}
  end

  test "upstream sources load from configuration" do
    assert {:ok, unit} = Catalog.fetch_unit(Catalog.build(), "members.add")
    assert unit.feature == "members"
    assert unit.operations == [{"members.invite", 1}]
    assert Map.keys(unit.outcomes) |> Enum.sort() == [:invalid, :rejected, :success]
  end

  test "a product app adds sources under its own key, including a list" do
    sources = upstream_sources()
    TestEnv.put_env_on_exit(:goodbase, :extra_feature_sources, sources)
    configured = Map.keys(Catalog.build().observed)

    TestEnv.put_env_on_exit(
      :goodbase,
      :extra_feature_sources,
      sources ++ [my_app: [Orders, Exports]]
    )

    catalog = Catalog.build()
    ids = Enum.map(catalog.units, & &1.id)
    assert ["members.add" | _] = ids
    assert Enum.take(ids, -3) == ["orders.checkout", "orders.api", "exports.nightly"]
    assert {:ok, %{source: source, routes: []}} = Catalog.fetch_unit(catalog, "orders.api")
    assert source =~ "my_app:"

    # A shared operation is observed once; revisions are distinct keys. The
    # configured sources, upstream's and any product's, keep theirs.
    assert {"members.invite", 1} in configured

    assert Enum.sort(Map.keys(catalog.observed) -- configured) ==
             [{"exports.run", 1}, {"orders.checkout", 2}, {"orders.price", 1}]

    assert catalog.observed |> Map.values() |> Enum.sort() ==
             Enum.to_list(0..(map_size(catalog.observed) - 1))
  end

  test "a plugin registers a feature source" do
    :ok =
      :application.load(
        {:application, :acme_features, [vsn: ~c"1.0.0", modules: [Plugin, Plugin.Source]]}
      )

    on_exit(fn -> Application.unload(:acme_features) end)

    record = %{
      id: "acme.features",
      app: :acme_features,
      entry: Plugin,
      activation: :account,
      grants: [],
      allowed_kinds: [:feature_source]
    }

    row = %{
      kind: :feature_source,
      key: "invoices",
      capability: nil,
      options: %{module: Plugin.Source}
    }

    Process.put(Plugin, [row])
    plugins = Plugins.Catalog.build!([record], %Hooks.Catalog{})
    sources = upstream_sources()
    TestEnv.put_env_on_exit(:goodbase, :extra_feature_sources, sources)

    catalog = Plugins.with_candidate(plugins, fn -> Catalog.build() end)

    assert {:ok, %{source: source, plugin: "acme.features"}} =
             Catalog.fetch_unit(catalog, "acme.features.invoices.send")

    assert source =~ "plugin acme.features feature_source invoices"

    assert {:ok, %{entrypoints: [{AcmeWeb.InvoiceLive, "send"}]}} =
             Catalog.fetch_unit(catalog, "acme.features.invoices.send")

    assert catalog.plugins == %{"acme.features" => :acme_features}
    # A plugin's unit may name an operation outside its ID.
    assert Map.has_key?(catalog.observed, {"invoices.send", 1})
    assert {:ok, %{plugin: nil}} = Catalog.fetch_unit(catalog, "members.add")

    # A host entry with the same key replaces the plugin's slot.
    TestEnv.put_env_on_exit(:goodbase, :extra_feature_sources, sources ++ [invoices: false])
    catalog = Plugins.with_candidate(plugins, fn -> Catalog.build() end)
    assert :error = Catalog.fetch_unit(catalog, "acme.features.invoices.send")

    for bad <- [%{module: String}, %{module: Plugin.Source, extra: 1}] do
      Process.put(Plugin, [%{row | options: bad}])
      assert_raise ArgumentError, fn -> Plugins.Catalog.build!([record], %Hooks.Catalog{}) end
    end
  end

  @fix %{
    "returns a malformed feature" => {%{id: "orders"}, ~r/Return exactly/},
    "has a bad feature id" => {%{id: "Orders", units: [@base]}, ~r/lowercase dotted name/},
    "has a unit missing a key" =>
      {%{id: "orders", units: [Map.delete(@base, :name)]}, ~r/missing :name\. Add it/},
    "has a unit with an unknown key" =>
      {%{id: "orders", units: [Map.merge(@base, %{outcome: %{}})]},
       ~r/unknown :outcome\. Use only/},
    "declares a unit twice" =>
      {%{id: "orders", units: [@base, Map.merge(@base, %{name: "Again"})]},
       ~r/declared twice\. Give each unit/},
    "names a malformed operation" =>
      {%{id: "orders", units: [Map.merge(@base, %{operations: ["Orders Checkout"]})]},
       ~r/is malformed\. Use the name/},
    "names a revision zero" =>
      {%{id: "orders", units: [Map.merge(@base, %{operations: [{"orders.checkout", 0}]})]},
       ~r/is malformed/},
    "lists an operation twice" =>
      {%{
         id: "orders",
         units: [Map.merge(@base, %{operations: ["orders.checkout", {"orders.checkout", 1}]})]
       }, ~r/operation twice\. List each/},
    "has no operations" =>
      {%{id: "orders", units: [Map.merge(@base, %{operations: []})]}, ~r/at least one operation/},
    "has a relative route" =>
      {%{id: "orders", units: [Map.merge(@base, %{routes: ["checkout"]})]},
       ~r/routes must be distinct paths/},
    "declares a fault" =>
      {%{id: "orders", units: [Map.merge(@base, %{outcomes: %{failed: "nothing"}})]},
       ~r/fault :failed\. Remove it/},
    "declares an unknown outcome" =>
      {%{id: "orders", units: [Map.merge(@base, %{outcomes: %{done: "yes"}})]},
       ~r/unknown outcome :done\. Use/},
    "leaves an outcome blank" =>
      {%{id: "orders", units: [Map.merge(@base, %{outcomes: %{success: " "}})]},
       ~r/Say what must then be true/},
    "has a name that is not UTF-8" =>
      {%{id: "orders", units: [Map.merge(@base, %{name: <<255>>})]}, ~r/needs a name such as/},
    "has no outcomes" =>
      {%{id: "orders", units: [Map.merge(@base, %{outcomes: %{}})]}, ~r/needs outcomes mapped/},
    "names an entry point without its event" =>
      {%{id: "orders", units: [Map.merge(@base, %{entrypoints: [ShopWeb.CheckoutLive]})]},
       ~r/entrypoints must be page events/},
    "names an Erlang module as an entry point" =>
      {%{id: "orders", units: [Map.merge(@base, %{entrypoints: [{:lists, "place"}]})]},
       ~r/entrypoints must be page events/},
    "names an entry point event with a space" =>
      {%{
         id: "orders",
         units: [Map.merge(@base, %{entrypoints: [{ShopWeb.CheckoutLive, "pl ace"}]})]
       }, ~r/entrypoints must be page events/},
    "lists an entry point twice" =>
      {%{
         id: "orders",
         units: [
           Map.merge(@base, %{
             entrypoints: [{ShopWeb.CheckoutLive, "place"}, {ShopWeb.CheckoutLive, "place"}]
           })
         ]
       }, ~r/"orders.checkout" lists an entry point twice/},
    "gives one page event to two units" =>
      {%{
         id: "orders",
         units: [
           Map.merge(@base, %{entrypoints: [{ShopWeb.CheckoutLive, "place"}]}),
           Map.merge(@base, %{
             id: "orders.refund",
             entrypoints: [{ShopWeb.RefundLive, "refund"}, {ShopWeb.CheckoutLive, "place"}]
           })
         ]
       },
       ~r/unit "orders.refund" entry point \{ShopWeb.CheckoutLive, "place"\} is already unit "orders.checkout"'s/}
  }

  test "a unit's entry points are kept in order, and a unit without them has none" do
    entrypoints = [{ShopWeb.CheckoutLive, "place"}, {ShopWeb.CartComponent, "check-out"}]

    feature = %{
      id: "orders",
      units: [unit(%{entrypoints: entrypoints}), unit(%{id: "orders.api"})]
    }

    Process.put(Orders, feature)
    catalog = Catalog.build(strict: true, sources: product())
    assert {:ok, %{entrypoints: ^entrypoints}} = Catalog.fetch_unit(catalog, "orders.checkout")
    assert {:ok, %{entrypoints: []}} = Catalog.fetch_unit(catalog, "orders.api")
  end

  for {name, {feature, message}} <- @fix do
    @feature feature
    @message message
    test "a source that #{name} raises in strict mode and is skipped otherwise" do
      {raised, catalog, log} = both(@feature)

      assert raised =~
               "GoodBase.Features.CatalogTest.Orders (config :goodbase, :extra_feature_sources, my_app:)"

      assert raised =~ @message
      assert log =~ @message
      assert [%{source: source, message: msg}] = catalog.problems
      assert source =~ "CatalogTest.Orders"
      assert msg =~ @message
      # Only the bad entry is skipped.
      assert length(catalog.units) == max(length(Map.get(@feature, :units, [])) - 1, 0)
    end
  end

  test "a skipped unit keeps the source's other units and the bad entry readable" do
    feature = %{
      id: "orders",
      units: [unit(%{}), unit(%{id: "orders.refund", outcomes: %{oops: "x"}})]
    }

    {_raised, catalog, _log} = both(feature)
    assert [%{id: "orders.checkout"}] = catalog.units
    assert [%{entry: entry}] = catalog.problems
    assert entry =~ "orders.refund"
    assert [%{id: "orders", units: ["orders.checkout"]}] = catalog.features
  end

  test "a module that is not a source, or raises, skips the source and names the fix" do
    {raised, catalog, _} =
      both(nil, sources: [{"config :goodbase, :extra_feature_sources, my_app:", String}])

    assert raised =~ "String (config :goodbase, :extra_feature_sources, my_app:)"
    assert raised =~ "Add `@behaviour GoodBase.Features.Source`"
    assert catalog.units == []

    {raised, _, _} =
      both(nil, sources: [{"config :goodbase, :extra_feature_sources, my_app:", Raises}])

    assert raised =~ "could not be read: (RuntimeError) no repo. Make feature/0 return"
  end

  test "a throw, an exit or an unexpected shape is a problem, never a crash" do
    good = unit(%{id: "orders.ok"})

    for feature <- [
          fn -> throw(:x) end,
          fn -> exit(:noproc) end,
          fn -> %{id: "orders", units: [good | :improper]} end,
          fn -> %{id: "orders", units: [good, unit(%{outcomes: ~D[2026-01-01]})]} end,
          fn -> %{id: "orders", units: [good, unit(%{operations: ["orders.c" | :x]})]} end
        ] do
      Process.put(Raises, feature)
      sources = [{"my_app:", __MODULE__.Lazy}]

      assert_raise ArgumentError, ~r/Lazy \(my_app:\)/, fn ->
        Catalog.build(strict: true, sources: sources)
      end

      {catalog, _} = with_log(fn -> Catalog.build(strict: false, sources: sources) end)
      assert [%{source: "GoodBase.Features.CatalogTest.Lazy (my_app:)"}] = catalog.problems
      assert Enum.map(catalog.units, & &1.id) in [[], ["orders.ok"]]
    end

    TestEnv.put_env_on_exit(:goodbase, GoodBase.Features, %{strict: true})
    {catalog, _} = with_log(fn -> Catalog.build(sources: product()) end)
    assert [%{message: message}] = catalog.problems
    assert message =~ "Use a keyword list"
    assert [_, _] = catalog.units
  end

  test "a feature declared twice keeps the first source" do
    sources = [{"first:", Orders}, {"second:", Orders}]
    {raised, catalog, _} = both(nil, sources: sources)
    assert raised =~ "Orders (second:): feature \"orders\" is declared twice"
    assert [%{source: "GoodBase.Features.CatalogTest.Orders (first:)"}] = catalog.features
  end

  test "a malformed registry is a problem, not a crash" do
    for registry <- [%{my_app: Orders}, [Orders]] do
      TestEnv.put_env_on_exit(:goodbase, :extra_feature_sources, registry)

      assert_raise ArgumentError, ~r/must be a keyword list/, fn ->
        Catalog.build(strict: true)
      end

      {catalog, _log} = with_log(fn -> Catalog.build(strict: false) end)
      assert [%{source: "config :goodbase, :extra_feature_sources"}] = catalog.problems
    end
  end

  defp many(n) do
    %{
      id: "orders",
      units:
        for i <- 1..n do
          unit(%{id: "orders.u#{i}", operations: ["orders.op#{i}"]})
        end
    }
  end

  test "more than 32 observed operations raises, or observes the first 32" do
    {raised, catalog, _} = both(many(33))
    assert raised =~ "33 of the host's operations are observed, more than the limit of 32"
    assert raised =~ "\"orders.op33\" are not observed. Turn some off with `observe:"
    assert map_size(catalog.observed) == 32
    refute Map.has_key?(catalog.observed, {"orders.op33", 1})
    assert length(catalog.units) == 33
  end

  defmodule Many do
    @behaviour GoodBase.Features.Source
    @impl true
    def feature do
      %{
        id: "acme.many",
        units:
          for i <- 1..40 do
            %{
              id: "acme.many.u#{i}",
              name: "Unit #{i}",
              operations: ["acme.many.op#{i}"],
              outcomes: %{success: "it worked"}
            }
          end
      }
    end
  end

  defp plugin(id, module), do: {"plugin #{id} feature_source x", module, %{id: id, app: :acme}}

  test "a plugin past the limit never raises, and the host's operations are observed first" do
    Process.put(Orders, many(5))
    # The plugin is listed first, as :sources may put it, and is still observed after the host.
    sources = [plugin("acme.many", Many) | product()]
    catalog = Catalog.build(strict: true, sources: sources)

    assert catalog.problems == []
    assert length(catalog.units) == 45
    assert map_size(catalog.observed) == 32
    for i <- 1..5, do: assert(Map.has_key?(catalog.observed, {"orders.op#{i}", 1}))
    assert catalog.observed[{"acme.many.op1", 1}] == 5
    assert Map.has_key?(catalog.observed, {"acme.many.op27", 1})
    assert catalog.over_limit == for(i <- 28..40, do: {"acme.many.op#{i}", 1})

    # Turned off is not over the limit.
    catalog =
      Catalog.build(strict: true, sources: sources, observe: %{"acme.many.op40" => false})

    assert List.last(catalog.over_limit) == {"acme.many.op39", 1}
  end

  test "the host alone past the limit is still a mistake, even with a plugin" do
    {raised, catalog, _} = both(many(33), sources: [plugin("acme.many", Many) | product()])
    assert raised =~ "33 of the host's operations are observed, more than the limit of 32"
    assert raised =~ "\"orders.op33\" are not observed"
    refute raised =~ "acme.many"

    assert catalog.over_limit == [
             {"orders.op33", 1} | for(i <- 1..40, do: {"acme.many.op#{i}", 1})
           ]
  end

  test "a plugin's feature and unit IDs start with its plugin ID" do
    feature = %{
      id: "acme.many.orders",
      units: [
        unit(%{id: "acme.many.orders.checkout", operations: ["members.invite"]}),
        unit(%{id: "orders.refund"}),
        unit(%{id: "acme.manyorders.refund"})
      ]
    }

    {raised, catalog, _} = both(feature, sources: [plugin("acme.many", Orders)])

    assert raised =~
             ~s(unit "orders.refund" must start with the plugin ID "acme.many.". Rename it, such as "acme.many.orders.refund")

    assert raised =~ ~s(unit "acme.manyorders.refund" must start with the plugin ID "acme.many.")
    assert [%{plugin: "acme.many"}, %{plugin: "acme.many"}] = catalog.problems
    assert [%{id: "acme.many.orders.checkout", plugin: "acme.many"}] = catalog.units
    assert [%{id: "acme.many.orders", plugin: "acme.many"}] = catalog.features

    {raised, catalog, _} = both(nil, sources: [plugin("acme.many", Orders)])
    assert raised =~ ~s(feature "orders" must start with the plugin ID "acme.many.")
    assert catalog.units == []

    {raised, _, _} = both(nil, sources: [plugin("acme.my-plugin", Orders)])
    assert raised =~ ~s(can't start with the plugin ID "acme.my-plugin", which has characters)
  end

  test "observe: false turns an operation off and brings the count under the limit" do
    Process.put(Orders, many(33))
    catalog = Catalog.build(strict: true, sources: product(), observe: %{"orders.op1" => false})
    assert catalog.problems == []
    assert map_size(catalog.observed) == 32
    refute Map.has_key?(catalog.observed, {"orders.op1", 1})
  end

  test "observe rejects unknown names and non-boolean values" do
    {raised, catalog, _} =
      both(nil, observe: %{"orders.chekout" => false, "orders.price" => "no"})

    assert raised =~
             "config :goodbase, GoodBase.Features: observe names \"orders.chekout\", which no unit declares. Fix the name or remove it"

    assert raised =~ "observe \"orders.price\" is \"no\". Use true or false"
    assert Map.has_key?(catalog.observed, {"orders.price", 1})

    {raised, _, _} = both(nil, observe: [orders: false])
    assert raised =~ "Use a map such as"
  end

  test "a counts provider must implement the behaviour" do
    {raised, catalog, _} = both(nil, counts: String)
    assert raised =~ "counts String is not a GoodBase.Features.Counts"
    assert catalog.counts == nil
  end

  describe "published catalog" do
    setup do
      on_exit(fn -> Features.publish!() end)
    end

    defmodule FakeCounts do
      @behaviour GoodBase.Features.Counts
      @impl true
      def counts(keys, %{from: from}) do
        bucket = %{at: from, build_id: "b1", coverage: :partial, outcomes: %{success: 3}}
        minutes = %{recorded: 1, not_recorded: 0, no_collector: 0}
        {:ok, Map.new(keys, &{&1, %{buckets: [bucket], p95_us: 1024, minutes: minutes}})}
      end
    end

    test "slot looks up observed operations by name and revision" do
      Process.put(Orders, nil)
      Features.publish!(sources: product(), strict: true)

      assert {:ok, slot} = Features.slot("orders.checkout", 2)
      assert slot in 0..31
      assert :error = Features.slot("orders.checkout", 1)
      assert :error = Features.slot("members.invite", 1)
      assert Features.observed() == Features.catalog().observed
    end

    test "production publishes the valid entries and keeps the problems readable" do
      Process.put(Orders, %{
        id: "orders",
        units: [unit(%{}), unit(%{id: "orders.x", outcomes: %{}})]
      })

      capture_log(fn -> Features.publish!(sources: product(), strict: false) end)
      assert {:ok, 0} = Features.slot("orders.checkout", 1)
      assert [%{message: message, entry: entry}] = Features.catalog().problems
      assert message =~ "needs outcomes"
      assert entry =~ "orders.x"
    end

    test "counts come from the configured provider, or say none is configured" do
      window = %{from: ~U[2026-12-01 00:00:00Z], to: ~U[2026-12-02 00:00:00Z], bucket_seconds: 60}
      Features.publish!(sources: product(), strict: true, counts: nil)
      assert {:error, :not_configured} = Features.counts([{"orders.price", 1}], window)

      Features.publish!(sources: product(), strict: true, counts: FakeCounts)

      assert {:ok, %{{"orders.price", 1} => %{buckets: [%{coverage: :partial}], p95_us: 1024}}} =
               Features.counts([{"orders.price", 1}], window)
    end
  end
end
