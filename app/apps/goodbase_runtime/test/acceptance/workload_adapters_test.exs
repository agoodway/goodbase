Code.require_file("workload_adapters_helper.exs", __DIR__)

defmodule GoodBase.Runtime.WorkloadAdaptersTest do
  use ExUnit.Case, async: true
  alias GoodBase.Features
  alias GoodBase.Features.Catalog
  alias GoodBase.Runtime.Verification.Artifacts.Manifest
  alias GoodBase.Runtime.WorkloadAdapters

  @plans Path.join(__DIR__, "workloads.json")

  test "every registered plan resolves both server adapters" do
    plans = @plans |> File.read!() |> Jason.decode!()
    assert plans != []
    assert Enum.uniq_by(plans, & &1["id"]) == plans

    for plan <- plans do
      {setup, seed} = WorkloadAdapters.fixture(plan["fixture"])
      assert is_function(setup, 1)
      assert is_function(seed, 0)
      assert is_function(WorkloadAdapters.oracle(plan["oracle"]), 1)
    end
  end

  test "every registered plan names the unit whose page it drives" do
    views =
      for %{path: path, metadata: %{phoenix_live_view: {view, _, _, _}}} <-
            GoodBaseWeb.Router.__routes__(),
          into: %{},
          do: {path, inspect(view)}

    for %{"id" => id, "root" => %{"view" => view}} = plan <-
          @plans |> File.read!() |> Jason.decode!() do
      unit = plan["unit"]

      assert {:ok, %{routes: routes}} = Catalog.fetch_unit(Features.catalog(), unit),
             "workload #{id} names unit #{inspect(unit)}, which no feature source declares. " <>
               "Set unit in workloads.json to an ID that mix goodbase.units prints"

      assert view in Enum.map(routes, &views[&1]),
             "workload #{id} drives #{view}, but unit #{unit} lists #{inspect(routes)}. " <>
               "Change the unit in workloads.json, or its routes in the feature source"
    end
  end

  test "every registered plan freezes into a valid manifest" do
    for plan <- @plans |> File.read!() |> Jason.decode!() do
      samples = List.duplicate(%{observation_id: nil, outcome: "unknown"}, plan["trials"])
      manifest = plan |> WorkloadAdapters.manifest(samples) |> Jason.encode!() |> Jason.decode!()
      assert Manifest.valid?(manifest), "#{plan["id"]} can't be frozen: #{inspect(manifest)}"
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
