defmodule GoodBase.Issues.PluginTest do
  use ExUnit.Case, async: true

  alias GoodBase.Issues.{Plugin, Workloads}

  test "capture has one required owner independent of the two optional workloads" do
    assert Code.ensure_loaded?(Plugin)
    rows = Plugin.registrations()
    assert [%{options: runtime}] = Enum.filter(rows, &(&1.kind == :runtime))
    assert %{scope: :node, startup: :required, supervisor: GoodBase.Issues.Supervisor} = runtime
    refute Map.has_key?(runtime, :workload)
    assert [%{options: %{module: Workloads}}] = Enum.filter(rows, &(&1.kind == :workload_source))

    assert [goodbase_issues: :retention, goodbase_issues: :cloud_ip_blocker] =
             Workloads.workloads()
  end
end
