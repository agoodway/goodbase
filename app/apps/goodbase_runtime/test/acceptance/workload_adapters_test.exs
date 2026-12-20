Code.require_file("workload_adapters_helper.exs", __DIR__)

defmodule GoodBase.Runtime.WorkloadAdaptersTest do
  use ExUnit.Case, async: true
  alias GoodBase.Runtime.WorkloadAdapters

  test "every registered plan resolves both server adapters" do
    plans = Path.join(__DIR__, "workloads.json") |> File.read!() |> Jason.decode!()
    assert plans != []
    assert Enum.uniq_by(plans, & &1["id"]) == plans

    for plan <- plans do
      {setup, seed} = WorkloadAdapters.fixture(plan["fixture"])
      assert is_function(setup, 1)
      assert is_function(seed, 0)
      assert is_function(WorkloadAdapters.oracle(plan["oracle"]), 1)
    end
  end

  test "unknown fixture and oracle IDs never fall back to a default" do
    assert_raise FunctionClauseError, fn -> WorkloadAdapters.fixture("other") end
    assert_raise FunctionClauseError, fn -> WorkloadAdapters.oracle("other") end
  end

  test "a visible confirmation alone cannot pass a trial" do
    assert {%{outcome: "failed"}, %{observation_id: "o", browser: true, database: false}} =
             WorkloadAdapters.result("o", "ok", false)

    assert {%{outcome: "unknown"}, %{database: nil}} =
             WorkloadAdapters.result("o", "ok", :unknown)

    assert {%{outcome: "unknown"}, %{browser: nil}} =
             WorkloadAdapters.result("o", "unknown", true)

    assert {%{outcome: "failed"}, _} = WorkloadAdapters.result("o", "failed", true)
    assert {%{outcome: "ok"}, _} = WorkloadAdapters.result("o", "ok", true)
  end
end
