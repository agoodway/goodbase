defmodule GoodBase.CDC.PluginTest do
  use ExUnit.Case, async: true
  alias GoodBase.CDC.Plugin
  alias GoodBase.CDC.Triggers.ActionJob

  test "the native entry binds the required node runtime and PgFlow action job" do
    assert Application.spec(:goodbase_cdc, :mod) in [nil, []]
    assert Code.ensure_loaded?(Plugin)
    assert %{"id" => "goodbase.cdc", "schema" => nil} = Plugin.manifest()

    assert [
             %{kind: :workload_source, options: %{module: source}},
             %{kind: :pgflow_group, options: %{module: Plugin, workload: {:goodbase, :pgflow}}},
             %{kind: :runtime, options: %{workload: key, startup: :required, scope: :node}}
           ] =
             Plugin.registrations()

    assert %{jobs: [{ActionJob, [scope: :installation]}], flows: [], dynamic: []} =
             Plugin.definitions()

    assert [:goodbase_cdc] == source.workloads()
    assert key == :goodbase_cdc
  end
end
