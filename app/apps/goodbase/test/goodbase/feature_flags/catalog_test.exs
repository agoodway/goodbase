defmodule GoodBase.FeatureFlags.CatalogTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.FeatureFlags
  alias GoodBase.FeatureFlags.{Catalog, Definition}

  defmodule BillingSource do
    @behaviour GoodBase.FeatureFlags.Source

    @impl true
    def key, do: "billing"

    @impl true
    def name, do: "Billing"

    @impl true
    def flags do
      [
        %Definition{
          name: "new_checkout",
          description: "Redesigned checkout flow.",
          owner: "billing",
          sunset_on: ~D[2026-12-31]
        },
        %Definition{
          name: "legacy_tax",
          description: "Old tax calculator.",
          owner: "billing",
          sunset_on: ~D[2026-01-15]
        }
      ]
    end
  end

  defmodule ExtraSource do
    @behaviour GoodBase.FeatureFlags.Source

    @impl true
    def key, do: "extra"

    @impl true
    def name, do: "Extra"

    @impl true
    def flags do
      [
        Definition.new(name: :extra_flag, description: "From optional app", owner: "platform")
      ]
    end
  end

  defmodule EmptySource do
    @behaviour GoodBase.FeatureFlags.Source

    @impl true
    def key, do: "empty_source"

    @impl true
    def name, do: "Empty"

    @impl true
    def flags, do: []
  end

  defmodule DuplicateFlagSource do
    @behaviour GoodBase.FeatureFlags.Source

    @impl true
    def key, do: "dup_flag"

    @impl true
    def name, do: "Dup"

    @impl true
    def flags, do: [%Definition{name: "new_checkout"}]
  end

  defmodule DuplicateKeySource do
    @behaviour GoodBase.FeatureFlags.Source

    @impl true
    def key, do: "billing"

    @impl true
    def name, do: "Billing 2"

    @impl true
    def flags, do: [%Definition{name: "unique_flag"}]
  end

  defmodule BadNameSource do
    @behaviour GoodBase.FeatureFlags.Source

    @impl true
    def key, do: "bad_name"

    @impl true
    def name, do: "Bad"

    @impl true
    def flags, do: [%Definition{name: "BadName"}]
  end

  defmodule TooLongNameSource do
    @behaviour GoodBase.FeatureFlags.Source

    @impl true
    def key, do: "long_name"

    @impl true
    def name, do: "Long"

    @impl true
    def flags, do: [%Definition{name: "a" <> String.duplicate("b", 60)}]
  end

  defmodule TooLongDescSource do
    @behaviour GoodBase.FeatureFlags.Source

    @impl true
    def key, do: "long_desc"

    @impl true
    def name, do: "LongDesc"

    @impl true
    def flags, do: [%Definition{name: "ok_flag", description: String.duplicate("x", 501)}]
  end

  defmodule BadSunsetSource do
    @behaviour GoodBase.FeatureFlags.Source

    @impl true
    def key, do: "bad_sunset"

    @impl true
    def name, do: "BadSunset"

    @impl true
    def flags, do: [%Definition{name: "ok_flag", sunset_on: "2026-12-31"}]
  end

  setup do
    prev_extra = Application.get_env(:goodbase, :extra_feature_flag_sources)
    prev_ff = Application.get_env(:goodbase, GoodBase.FeatureFlags)

    on_exit(fn ->
      restore_env(:extra_feature_flag_sources, prev_extra)
      restore_env(GoodBase.FeatureFlags, prev_ff)
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:goodbase, key)
  defp restore_env(key, val), do: Application.put_env(:goodbase, key, val)

  describe "Catalog defaults and composition" do
    test "defaults to empty and unconfigured" do
      Application.delete_env(:goodbase, :extra_feature_flag_sources)
      Application.delete_env(:goodbase, GoodBase.FeatureFlags)

      assert Catalog.sources() == []
      refute Catalog.configured?()
      assert Catalog.all() == []
      assert Catalog.fetch(:anything) == :error
      assert :ok == Catalog.validate!()
    end

    test "treats a registered source that declares no flags as unconfigured" do
      Application.put_env(:goodbase, :extra_feature_flag_sources, empty: EmptySource)
      Application.delete_env(:goodbase, GoodBase.FeatureFlags)

      assert Catalog.sources() == [EmptySource]
      assert Catalog.all() == []
      refute Catalog.configured?()
      assert :ok == Catalog.validate!()
    end

    test "merges :extra_feature_flag_sources (ignoring nil/false) and user-app :sources" do
      Application.put_env(:goodbase, :extra_feature_flag_sources,
        off: false,
        empty: nil,
        extra: ExtraSource
      )

      Application.put_env(:goodbase, GoodBase.FeatureFlags, sources: [BillingSource])

      assert :ok == Catalog.validate!()
      assert Catalog.configured?()
      assert Catalog.sources() == [ExtraSource, BillingSource]

      assert Enum.map(Catalog.all(), &{&1.name, &1.source}) == [
               {"extra_flag", "Extra"},
               {"legacy_tax", "Billing"},
               {"new_checkout", "Billing"}
             ]

      assert {:ok, %Definition{name: "new_checkout", source: "Billing"}} =
               Catalog.fetch("new_checkout")

      assert {:ok, %Definition{name: "extra_flag", source: "Extra"}} = Catalog.fetch(:extra_flag)
      assert Catalog.fetch("missing") == :error
    end

    test "validate!/0 rejects bad modules, duplicate source keys, malformed/duplicate names, long descriptions, and invalid sunset_on" do
      for sources <- [
            [NotARealModule],
            [BillingSource, DuplicateKeySource],
            [BillingSource, DuplicateFlagSource],
            [BadNameSource],
            [TooLongNameSource],
            [TooLongDescSource],
            [BadSunsetSource]
          ] do
        Application.put_env(:goodbase, GoodBase.FeatureFlags, sources: sources)

        assert_raise ArgumentError, fn ->
          Catalog.validate!()
        end
      end
    end
  end

  describe "FeatureFlags.list_catalog_entries/1 and advisory invariant" do
    test "classifies :configured, :past_sunset, :unconfigured, and :unregistered accurately" do
      Application.put_env(:goodbase, :extra_feature_flag_sources, extra: ExtraSource)
      Application.put_env(:goodbase, GoodBase.FeatureFlags, sources: [BillingSource])

      {:ok, _} = FeatureFlags.create_flag(%{name: "new_checkout", enabled: true})
      {:ok, _} = FeatureFlags.create_flag(%{name: "legacy_tax", enabled: true})
      {:ok, _} = FeatureFlags.create_flag(%{name: "adhoc_switch", enabled: false})

      entries = FeatureFlags.list_catalog_entries(~D[2026-06-01])
      by_name = Map.new(entries, &{&1.name, &1})

      assert by_name["new_checkout"].status == :configured
      assert by_name["new_checkout"].flag != nil
      assert by_name["new_checkout"].definition.owner == "billing"

      assert by_name["legacy_tax"].status == :past_sunset
      assert by_name["legacy_tax"].flag != nil

      assert by_name["extra_flag"].status == :unconfigured
      assert by_name["extra_flag"].flag == nil
      assert by_name["extra_flag"].definition.source == "Extra"

      assert by_name["adhoc_switch"].status == :unregistered
      assert by_name["adhoc_switch"].definition == nil
      assert by_name["adhoc_switch"].flag != nil
    end

    test "declared but unconfigured or deleted flags evaluate to false / :missing" do
      Application.put_env(:goodbase, :extra_feature_flag_sources, extra: ExtraSource)
      Application.put_env(:goodbase, GoodBase.FeatureFlags, sources: [BillingSource])

      assert FeatureFlags.evaluate(:extra_flag) == %{enabled?: false, reason: :missing}
      refute FeatureFlags.enabled?(:extra_flag)

      {:ok, flag} = FeatureFlags.create_flag(%{name: "new_checkout", enabled: true})
      assert FeatureFlags.enabled?(:new_checkout)

      {:ok, _} = FeatureFlags.delete_flag(flag)
      assert FeatureFlags.evaluate(:new_checkout) == %{enabled?: false, reason: :missing}
    end
  end
end
