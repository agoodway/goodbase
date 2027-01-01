defmodule GoodBaseBench.BudgetTest do
  use ExUnit.Case, async: true
  alias GoodBaseBench.Budget

  setup_all do
    {:ok, budget} = Budget.load(Budget.default_path())

    checks =
      for target <-
            ~w(control query callback_start callback_stop operation_start operation_stop writer),
          input <- ~w(units_1 units_10 units_32),
          scope = target <> "/" <> input,
          id <-
            ~w(setup.equal saves.incomplete saves.missing query.content state.carried events.lost breaker.closed handlers.exact handlers.none),
          target != "writer" or id != "setup.equal",
          suffix <- suffixes(id),
          do: passed(id, scope <> suffix)

    measurements =
      for {name, baseline} <- budget["reductions_per_call"],
          input <- budget["inputs"],
          metric <- ~w(reductions allocation),
          metric == "reductions" or not String.starts_with?(name, "writer") do
        %{
          "scenario" => name,
          "input" => input,
          "metric" => metric,
          "statistic" => "average",
          "value" => if(metric == "reductions", do: baseline, else: 4000)
        }
      end

    collector =
      for {name, baseline} <- budget["collector"]["reductions_per_call"],
          input <- budget["collector"]["inputs"] do
        %{
          "scenario" => name,
          "input" => input,
          "metric" => "reductions",
          "statistic" => "average",
          "value" => baseline
        }
      end

    run = %{
      "profile" => "runtime.smoke",
      "environment" => %{"otp" => "27"},
      "checks" =>
        checks ++ [passed("goodbase.not_started", "runtime"), passed("build.id", "runtime")],
      "measurements" => measurements ++ collector
    }

    %{budget: budget, run: run}
  end

  defp suffixes("handlers.exact"), do: ~w(/before /after)
  defp suffixes("handlers.none"), do: ["/stopped"]
  defp suffixes(_), do: [""]
  defp passed(id, scope), do: %{"id" => id, "scope" => scope, "status" => "pass"}

  test "each scoped check must be present once and pass", %{run: run, budget: budget} do
    assert length(run["checks"]) == 209

    for check <- run["checks"] do
      incomplete = update_in(run["checks"], &List.delete(&1, check))
      assert {:error, message} = Budget.validate(incomplete)
      assert message =~ check["id"] and message =~ check["scope"]
    end

    lost = passed("events.lost", "query/units_32")
    rest = List.delete(run["checks"], lost)

    for {checks, code} <- [
          {rest, "check.missing"},
          {[%{lost | "status" => "fail"} | rest], "check.fail"},
          {[lost | run["checks"]], "check.duplicate"}
        ] do
      bad = %{run | "checks" => checks}
      assert {:error, _} = Budget.validate(bad)
      assert %{"exit_code" => 1, "failures" => [%{"code" => ^code}]} = Budget.check(bad, budget)
    end
  end

  test "an average cannot be replaced with a median or repeated", %{run: run, budget: budget} do
    for point <- run["measurements"] do
      median = %{point | "statistic" => "p50"}
      rest = List.delete(run["measurements"], point)
      bad = %{run | "measurements" => [median | rest]}
      # Plain Runtime runs have no collector points to validate.
      unless String.starts_with?(point["scenario"], "collector_"),
        do: assert({:error, _} = Budget.validate(bad))

      assert %{"verdict" => "fail"} = Budget.check(bad, budget)

      assert {:error, _} =
               Budget.validate(%{run | "measurements" => [point | run["measurements"]]})
    end
  end

  test "OTP major is a budget constraint, not a cost-independent comparison constraint", %{
    run: run,
    budget: budget
  } do
    full = %{run | "profile" => "runtime"}
    assert %{"exit_code" => 0} = Budget.check(put_in(full["environment"]["otp"], "27.1"), budget)
    newer = put_in(full["environment"]["otp"], "28")
    assert :ok = Budget.validate(newer)
    assert %{"failures" => [%{"code" => "run.otp"}]} = Budget.check(newer, budget)
    assert {:error, _} = Budget.validate(%{run | "profile" => "runtime_sparse"})
  end

  test "each of 39 limits is inclusive; exceeding any one fails only the budget", %{
    run: run,
    budget: budget
  } do
    assert %{"exit_code" => 0, "points" => rows} = Budget.check(run, budget)
    assert length(rows) == 39

    assert for(%{"scenario" => "collector_" <> _} = r <- rows, do: r["input"]) ==
             List.duplicate(budget["collector"]["inputs"], 2) |> Enum.concat()

    for row <- rows do
      limit = row["baseline"] * 1.1
      assert %{"verdict" => "pass"} = Budget.check(measure(run, row, limit), budget)
      over = measure(run, row, limit + 0.01)
      assert :ok = Budget.validate(over)

      assert %{"verdict" => "fail", "failures" => [%{"code" => "budget.exceeded"}]} =
               Budget.check(over, budget)
    end
  end

  test "zero allocated bytes permits zero but no growth, without a percentage", %{
    run: run,
    budget: budget
  } do
    zero =
      update_in(run["measurements"], fn points ->
        for p <- points, do: if(p["metric"] == "allocation", do: %{p | "value" => 0.0}, else: p)
      end)

    assert %{"exit_code" => 0, "points" => rows} = Budget.check(zero, budget)
    allocation = &(&1 |> Enum.filter(fn r -> r["metric"] == "allocation" end) |> List.last())
    assert %{"delta_pct" => nil} = row = allocation.(rows)
    assert %{"exit_code" => 1, "points" => grown} = Budget.check(measure(zero, row, 1), budget)
    assert %{"delta_pct" => nil, "status" => "over"} = allocation.(grown)
  end

  test "the check requires the collector evidence it is given", %{run: run, budget: budget} do
    check = {"catalog.observed", "measured/operations_32"}
    point = {"collector_bare", "valid_ok.operations_1", "throughput", "average"}

    assert %{"exit_code" => 1, "failures" => failures} = Budget.check(run, budget, [check, point])

    assert [
             %{"code" => "check.missing", "field" => "catalog.observed"},
             %{"code" => "point.missing", "field" => "collector_bare/valid_ok.operations_1" <> _}
           ] = failures

    run = %{
      run
      | "checks" => [passed("catalog.observed", "measured/operations_32") | run["checks"]],
        "measurements" => [
          %{"scenario" => "collector_bare", "input" => "valid_ok.operations_1"}
          |> Map.merge(%{"metric" => "throughput", "statistic" => "average", "value" => 1})
          | run["measurements"]
        ]
    }

    assert %{"exit_code" => 0} = Budget.check(run, budget, [check, point])
  end

  defp measure(run, row, value) do
    key = ~w(scenario input metric)

    update_in(run["measurements"], fn points ->
      for p <- points,
          do: if(Map.take(p, key) == Map.take(row, key), do: %{p | "value" => value}, else: p)
    end)
  end
end
