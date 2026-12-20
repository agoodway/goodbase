defmodule GoodBase.Search.PackageTest do
  use ExUnit.Case, async: true
  alias GoodBase.Search.{Indexing, Plugin, Vectors}

  test "the bare selector includes both named workloads without adding an app workload" do
    keys = GoodBase.Search.Application.workloads()
    drain = {:goodbase_search, :drain}
    vectors = {:goodbase_search, :vectors}
    assert GoodBase.Workloads.select!(keys, "goodbase_search") == MapSet.new([drain, vectors])
    assert GoodBase.Workloads.select!(keys, "goodbase_search:drain") == MapSet.new([drain])
    assert GoodBase.Workloads.select!(keys, "goodbase_search:vectors") == MapSet.new([vectors])
  end

  test "both named selectors own authorized dynamic consumers with independent limits" do
    assert Code.ensure_loaded?(Plugin)

    groups =
      for %{kind: :pgflow_group, options: opts} <- Plugin.registrations(), into: %{} do
        %{jobs: [], flows: [], dynamic: [{job, options}]} = opts.module.definitions()

        assert job.__pgflow_handler__(hd(job.__pgflow_definition__().steps).slug) ==
                 Function.capture(job, :execute_authorized, 2)

        {opts.workload, {job, options}}
      end

    assert groups == %{
             {:goodbase_search, :drain} => {Indexing.Job, [scope: :installation]},
             {:goodbase_search, :vectors} =>
               {Vectors.Job, [scope: :installation, max_concurrency: 2]}
           }
  end
end
