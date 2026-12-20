defmodule GoodBase.Runtime.Verification.FactTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Verification.Fact
  alias GoodBase.Runtime.Verification.MetricRegistry

  @fixtures Path.expand("../../../fixtures/facts", __DIR__)

  test "every variant supplies a complete metric set with explicit scoped unknowns" do
    check_ids = Map.new(fixture("save.policy")["checks"], &{&1["id"], &1["metric"]})

    for variant <- fixture("variants") do
      metrics = metrics(variant)
      assert Enum.sort(Map.keys(metrics)) == MetricRegistry.names()
      assert :ok = Fact.validate_set(metrics)

      unknown =
        Enum.filter(variant["checks"], &is_nil(metrics[Map.fetch!(check_ids, &1)]["value"]))

      assert unknown == variant["expected"]["inconclusive"]
    end
  end

  test "individually valid facts cannot be joined across incompatible populations" do
    metrics = fixture("save.facts")["metrics"]
    total = %{metrics["db.total"] | "population" => 3, "samples" => 3}
    assert :ok = Fact.validate("db.total", total)
    assert {:error, :invalid_fact} = Fact.validate_set(Map.put(metrics, "db.total", total))
    assert {:error, :invalid_fact} = Fact.validate_set(Map.delete(metrics, "db.total"))

    roots = %{metrics["observation.roots"] | "value" => 2, "population" => 2, "samples" => 2}
    assert :ok = Fact.validate("observation.roots", roots)

    assert {:error, :invalid_fact} =
             Fact.validate_set(Map.put(metrics, "observation.roots", roots))
  end

  test "rejects malformed evidence, missing coverage and unregistered definitions" do
    metrics = fixture("save.facts")["metrics"]
    total = metrics["db.total"]
    assert :error = MetricRegistry.fetch("db.n_plus_one")

    for invalid <- [
          nil,
          %{},
          Map.delete(total, "samples"),
          Map.put(total, "query", "private"),
          %{total | "unit" => "ms"},
          %{total | "semantics" => "v2"},
          %{total | "value" => nil},
          %{total | "value" => -1},
          %{total | "value" => 0.0},
          %{total | "value" => 9_007_199_254_740_992},
          %{total | "samples" => 3},
          %{total | "samples" => 5},
          %{total | "population" => nil},
          %{total | "samples" => 0, "population" => 0},
          %{total | "omitted_refs" => -1},
          %{total | "refs" => [%{"kind" => "event", "id" => "ev_1"}]},
          %{total | "refs" => total["refs"] ++ total["refs"]},
          %{total | "value" => nil, "gaps" => [%{"code" => "private", "lost" => 1}]},
          %{total | "value" => 0, "gaps" => [%{"code" => "dropped", "lost" => 1}]}
        ] do
      assert {:error, :invalid_fact} = Fact.validate("db.total", invalid)
    end

    for name <- ~w(db.repeat db.queries observation.roots observation.exceptions) do
      assert {:error, :invalid_fact} = Fact.validate(name, Map.put(metrics[name], "value", 5))
    end
  end

  defp metrics(variant) do
    Map.new(fixture("save.facts")["metrics"], fn {name, fact} ->
      gaps = for gap <- variant["gaps"], name in gap["affects"], do: Map.take(gap, ~w(code lost))

      [population, samples] =
        Map.get(variant["coverage"], name, [fact["population"], fact["samples"]])

      value = if gaps == [], do: Map.get(variant["values"] || %{}, name, fact["value"])

      updated = %{
        fact
        | "population" => population,
          "samples" => samples,
          "gaps" => gaps,
          "value" => value
      }

      {name,
       if(value in [nil, 0], do: %{updated | "refs" => [], "omitted_refs" => 0}, else: updated)}
    end)
  end

  defp fixture(name),
    do: @fixtures |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()
end
