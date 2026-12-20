defmodule GoodBase.Workloads.CatalogTest do
  use ExUnit.Case, async: false

  @behaviour GoodBase.Workloads.Source

  alias GoodBase.TestEnv
  alias GoodBase.Workloads.Catalog

  @impl true
  def workloads do
    pools = for name <- Application.fetch_env!(:media_fixture, :pools), do: {:media_fixture, name}
    Application.get_env(:media_fixture, :jobs, []) ++ pools
  end

  setup do
    TestEnv.put_env_on_exit(:goodbase, :active_apps, [:goodbase, :media_fixture])
    TestEnv.put_env_on_exit(:goodbase, :extra_workloads, media_fixture: __MODULE__)
    TestEnv.put_env_on_exit(:media_fixture, :pools, [:video, :audio])
  end

  test "resolves configured names before the downstream app starts" do
    assert :ok = :application.load({:application, :media_fixture, [modules: [__MODULE__]]})
    on_exit(fn -> Application.unload(:media_fixture) end)

    assert Catalog.list() == [{:media_fixture, :audio}, {:media_fixture, :video}]
    assert :ok = Catalog.validate!({:media_fixture, :video})
    refute List.keymember?(Application.started_applications(), :media_fixture, 0)

    assert_raise ArgumentError, ~r/unknown workload :media_fixture/, fn ->
      Catalog.validate!(:media_fixture)
    end
  end

  test "only the owner can declare its app key alongside named workloads" do
    TestEnv.put_env_on_exit(:media_fixture, :jobs, [:media_fixture])
    assert :ok = Catalog.validate!(:media_fixture)

    Application.put_env(:media_fixture, :jobs, [:goodbase])
    assert_raise ArgumentError, ~r/invalid workload :goodbase for :media_fixture/, &Catalog.list/0
  end

  test "rejects an excluded owner even when its source is available" do
    Application.put_env(:goodbase, :active_apps, [:goodbase])

    assert_raise ArgumentError, ~r/inactive workload app :media_fixture/, fn ->
      Catalog.validate!({:media_fixture, :audio})
    end
  end

  test "rejects a misspelled name instead of falling back to its owner" do
    assert_raise ArgumentError, ~r/unknown workload .*:vido/, fn ->
      Catalog.validate!({:media_fixture, :vido})
    end
  end

  test "rejects duplicate configured names" do
    Application.put_env(:media_fixture, :pools, [:audio, :audio])
    assert_raise ArgumentError, ~r/duplicate workload/, &Catalog.list/0
  end
end
