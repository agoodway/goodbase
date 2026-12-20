Code.require_file("../../fixtures/plugins/acme_native/lib/data_migration.ex", __DIR__)

defmodule GoodBase.DataMigration.PluginSourceTest do
  use ExUnit.Case, async: false
  alias GoodBase.DataMigration.{Catalog, PluginSource}
  alias GoodBase.Plugins.Registration

  defmodule Host do
    use GoodBase.DataMigration, owner: "host", version: 1, dependencies: [{"acme.native", 1}]
    @impl true
    def run_batch(_, _, _), do: raise("unexpected execution")
  end

  defmodule Cycle do
    use GoodBase.DataMigration, owner: "acme.native", version: 1, dependencies: [{"host", 1}]
    @impl true
    def run_batch(_, _, _), do: raise("unexpected execution")
  end

  defmodule Rebuilt do
    def __data_migration__ do
      %{
        AcmeNative.DataMigration.__data_migration__()
        | module: __MODULE__,
          checksum: Process.get(__MODULE__)
      }
    end

    def run_batch(_, _, _), do: raise("unexpected execution")
  end

  test "a rebuilt plugin with the same registration changes the plan digest" do
    plugin = catalog([row(Rebuilt)])
    Process.put(Rebuilt, String.duplicate("a", 64))
    before = PluginSource.build!(plugin, [])
    Process.put(Rebuilt, String.duplicate("b", 64))
    after_build = PluginSource.build!(plugin, [])
    refute before.digest == after_build.digest

    assert_raise ArgumentError, ~r/checksum/, fn ->
      Catalog.validate_history!(after_build.definitions, before.definitions, [])
    end
  end

  defp row(module) do
    %Registration{
      plugin_id: "acme.native",
      kind: :data_migration,
      key: "backfill_labels",
      capability: nil,
      options: %{module: module}
    }
  end

  defp catalog(rows) do
    %GoodBase.Plugins.Catalog{
      order: ["acme.native"],
      by_id: %{"acme.native" => %{registrations: rows}}
    }
  end

  test "combined discovery orders host dependencies and binds revisions without running batches" do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_data_migrations, host: {"host", Host})
    r = row(AcmeNative.DataMigration)
    assert :ok = PluginSource.validate_catalog!(catalog([r]))
    assert %{definitions: [plugin, host], digest: digest} = PluginSource.build!(catalog([r]))
    assert plugin.owner == "acme.native"
    assert host.owner == "host"
    refute PluginSource.build!(catalog([%{r | revision: 2}])).digest == digest

    assert_raise ArgumentError, ~r/unknown migration dependency/, fn ->
      PluginSource.validate_catalog!(catalog([]))
    end

    assert_raise ArgumentError, ~r/cycle/, fn -> PluginSource.build!(catalog([row(Cycle)])) end

    assert_raise ArgumentError, ~r/duplicate/, fn ->
      PluginSource.build!(catalog([r, %{r | key: "other"}]))
    end

    assert_raise ArgumentError, ~r/owner/, fn -> PluginSource.validate!(row(Host)) end
  end

  test "removal requires completion or audited retirement for pending or parked owners" do
    %{definitions: [d]} = PluginSource.build!(catalog([row(AcmeNative.DataMigration)]), [])

    %{definitions: removed} = PluginSource.build!(catalog([]), [])

    assert_raise ArgumentError, ~r/unfinished/, fn ->
      Catalog.validate_history!(removed, [d], [d.owner])
    end

    assert :ok = Catalog.validate_history!(removed, [d], [])
    assert :ok = Catalog.validate_history!(removed, [d], [d.owner], retired: [d.owner])
  end
end
