defmodule GoodBase.Runtime.Verification.EvaluatorTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Verification.Evaluator
  alias GoodBase.Runtime.Verification.MetricRegistry

  @fixtures Path.expand("../../../fixtures/facts", __DIR__)
  @now "2026-12-13T15:00:04.000000Z"
  @max 9_007_199_254_740_991

  test "frozen assertions and comparisons reproduce every golden field" do
    for {name, policy} <- [{"save", "save"}, {"failed_with_loss", "save"}] do
      run = fixture(name <> ".run")
      assert Evaluator.run_id(run) == run["run_id"]
      assert evaluate(run, fixture(policy <> ".policy")) == fixture(name <> ".report")
    end

    assert compare(base(), candidate(), fixture("compare.policy")) == fixture("compare.report")
  end

  test "every FACT variant preserves independent checks, gaps and failure precedence" do
    for variant <- fixture("variants") do
      checks = Enum.filter(budgets()["checks"], &(&1["id"] in variant["checks"]))
      report = evaluate(variant_run(variant), %{budgets() | "checks" => checks})
      expected = variant["expected"]
      assert report["status"] == expected["status"], variant["name"]
      assert report["exit_code"] == expected["exit_code"]
      assert report["gate"]["candidate"] == expected["gate"]
      assert ids(report, "inconclusive") == expected["inconclusive"]
      assert ids(report, "fail") == expected["failed"]
      assert report["gaps"] == Enum.map(variant["gaps"], &Map.put(&1, "side", "candidate"))
    end
  end

  test "digest excludes both clocks, binds check order and rejects unsealed changes" do
    run = base()
    later = %{run | "frozen_at" => @now}
    assert :ok = Evaluator.validate_run(later)
    assert Evaluator.run_id(Map.drop(run, ~w(run_id frozen_at))) == run["run_id"]
    assert {:error, :invalid_run} = Evaluator.validate_run(%{run | "build_id" => "different"})
    assert {:ok, report} = Evaluator.evaluate(:assert, nil, later, budgets(), run["frozen_at"])
    original = evaluate(run)
    assert Map.delete(report, "evaluated_at") == Map.delete(original, "evaluated_at")
    reversed = evaluate(run, update_in(budgets()["checks"], &Enum.reverse/1))
    assert reversed["checks"] == Enum.reverse(report["checks"])
    refute reversed["policy_id"] == original["policy_id"]
    refute reversed["report_id"] == original["report_id"]
  end

  test "absolute bounds, signed differences and basis points are inclusive and directional" do
    policy =
      policy([
        {"eq", 144_000},
        {"gte", 144_000},
        {"lte", 144_000},
        {"delta_lte", -36_000},
        {"change_bp_lte", -2000}
      ])

    forward = compare(base(), candidate(), policy)
    assert forward["status"] == "pass"
    reverse = compare(candidate(), base(), policy)
    refute reverse["report_id"] == forward["report_id"]
    assert ids(reverse, "fail") == ~w(eq lte delta_lte change_bp_lte)
    assert Enum.all?(reverse["checks"], &(&1["delta"] == 36_000))
    miss = compare(base(), duration(candidate(), 144_001), policy)
    assert ids(miss, "fail") == ~w(eq lte delta_lte change_bp_lte)
    assert evaluate(base(), policy([{"gte", 180_001}]))["status"] == "fail"
  end

  test "one microsecond at a huge percentage boundary is not lost to rounding" do
    before = duration(base(), 9_000_000_000_000_000)
    after_run = duration(candidate(), 7_200_000_000_000_000)
    policy = fixture("compare.policy")
    assert [row] = compare(before, after_run, policy)["checks"]
    assert row["change_bp"] == ["-18000000000000000000", 9_000_000_000_000_000]
    assert row["status"] == "pass"

    assert compare(before, duration(candidate(), 7_200_000_000_000_001), policy)["status"] ==
             "fail"

    assert compare(duration(base(), 1), duration(candidate(), @max), policy)["status"] == "fail"
  end

  test "zero baselines block only percentages, including zero to zero" do
    for value <- [0, 1] do
      policy = policy([{"eq", value}, {"delta_lte", value}, {"change_bp_lte", 0}])
      report = compare(duration(base(), 0), duration(candidate(), value), policy)
      assert report["exit_code"] == 3
      assert ids(report, "pass") == ~w(eq delta_lte)
      assert List.last(report["checks"])["reasons"] == ["zero_baseline"]
      assert Enum.all?(report["checks"], &(&1["delta"] == value and is_nil(&1["change_bp"])))
    end
  end

  test "median and max choose the earliest tied trial and never discard a missing duration" do
    policy = median_policy()
    run = series([30, 20, 10, 30, 20])
    assert [row] = evaluate(run, policy)["checks"]
    assert row["candidate"] == 20
    assert Enum.all?(row["refs"], &(&1["trial"] == 2))
    assert [max_row] = evaluate(run, policy([{"lte", 30}]))["checks"]
    assert Enum.all?(max_row["refs"], &(&1["trial"] == 1))

    partial =
      run
      |> put_in(["samples", Access.at(2), "metrics", "live_view.handler", "value"], nil)
      |> put_in(["samples", Access.at(2), "gaps"], [
        gap(3, "missing_duration", ["live_view.handler"])
      ])

    assert [row] = evaluate(partial, policy)["checks"]
    assert row["candidate_values"] == [30, 20, nil, 30, 20]
    assert is_nil(row["candidate"])
    assert row["status"] == "inconclusive"
  end

  test "invalid candidate median is a policy error but mismatched baseline count is inconclusive" do
    for values <- [[1], [1, 2], [1, 2, 3, 4]] do
      run = sign(series(values))

      assert {:error, :invalid_policy} =
               Evaluator.evaluate(:assert, nil, run, median_policy(), @now)

      assert [row] = compare(run, series([1, 2, 3]), median_policy())["checks"]
      assert row["reasons"] == ["not_comparable"]
      assert row["baseline_values"] == values
      assert is_nil(row["baseline"])
      assert is_nil(row["delta"])
    end
  end

  test "incompatible runs retain absolute candidate violations without cross-run arithmetic" do
    for baseline <- [
          candidate(),
          put_in(base(), ["workload", "fixture"], "admin.utc.v2"),
          put_in(base(), ["environment", "otp"], "27"),
          %{base() | "environment" => nil},
          put_in(base(), ["samples", Access.at(0), "outcome"], "failed")
        ] do
      report = compare(baseline, candidate())
      assert report["status"] == "inconclusive"
      assert Enum.all?(report["checks"], &(is_nil(&1["delta"]) and is_nil(&1["change_bp"])))
      violation = compare(baseline, duration(candidate(), 180_001))
      assert violation["status"] == "fail"
      assert ids(violation, "fail") == ["save"]
    end
  end

  test "restart and missing build permit comparison, incompatible definitions block only affected rows" do
    restarted = %{base() | "runtime_id" => "ri_" <> String.duplicate("f", 32), "build_id" => nil}
    report = compare(base(), restarted)
    assert report["status"] == "pass"
    assert [%{"code" => "build_unavailable"}] = report["gaps"]
    assert [_, queries | _] = report["checks"]
    assert Enum.map(queries["refs"], & &1["side"]) == ~w(baseline baseline candidate candidate)
    assert queries["omitted_refs"] == 6

    other =
      put_in(
        restarted,
        ["samples", Access.at(0), "metrics", "db.repeat", "semantics"],
        "other.v2"
      )

    report = compare(base(), other)
    assert ids(report, "inconclusive") == ["fanout"]
    assert is_nil(Enum.at(report["checks"], 3)["delta"])
  end

  test "counts survive trace contamination, unknown trace mode and disabled equality" do
    for trace <- ~w(on unknown) do
      run = put_in(base(), ["environment", "capture", "trace"], trace)
      report = evaluate(run)
      assert ids(report, "inconclusive") == ~w(total save)
      assert ids(report, "pass") == ~w(clean queries fanout)
    end

    run = put_in(base(), ["environment", "capture", "equality"], false)
    assert ids(evaluate(run), "inconclusive") == ["fanout"]
  end

  test "an unclosed root is unknown, an exceptional termination wins over an unknown oracle" do
    run = put_in(base(), ["samples", Access.at(0), "metrics", "live_view.handler", "value"], nil)

    for {code, expected} <- [{"missing_stop", "inconclusive"}, {"exceptional_root", "fail"}] do
      incomplete =
        put_in(run, ["samples", Access.at(0), "gaps"], [gap(1, code, ["live_view.handler"])])

      assert evaluate(incomplete)["gate"]["candidate"] == expected
      unknown = put_in(incomplete, ["samples", Access.at(0), "outcome"], "unknown")
      report = evaluate(unknown)
      assert report["status"] == expected
      assert ids(report, "inconclusive") == ["save"]
    end
  end

  test "a missing trial remains in its declared position and cannot be treated as zero" do
    run = series([1, 2, 3])
    missing = hd(run["samples"])

    metrics =
      Map.new(missing["metrics"], fn {name, m} ->
        {name, %{m | "value" => nil, "refs" => [], "omitted_refs" => 0}}
      end)

    empty = Map.new(missing, fn {key, _} -> {key, nil} end)

    sample = %{
      empty
      | "metrics" => metrics,
        "outcome" => "unknown",
        "gaps" => [gap(2, "missing_trial", ["workload" | MetricRegistry.names()])]
    }

    report = evaluate(put_in(run, ["samples", Access.at(1)], sample), median_policy())
    assert report["exit_code"] == 3
    assert [_, nil, _] = report["candidate"]["observations"]
    assert [%{"candidate_values" => [1, nil, 3], "candidate" => nil}] = report["checks"]
  end

  test "required gaps sort first, deduplicate by affected set and determine verdict before clipping" do
    run = series(Enum.to_list(1..10))

    samples =
      Enum.with_index(run["samples"], 1)
      |> Enum.map(fn {sample, n} ->
        gaps =
          for code <- ~w(dropped evicted sampled truncated),
              do: gap(n, code, ~w(db.total db.repeat))

        duplicate = gap(n, "dropped", ~w(db.repeat db.total))

        sample
        |> put_in(["metrics", "db.total", "value"], nil)
        |> put_in(["metrics", "db.repeat", "value"], nil)
        |> Map.put("gaps", [duplicate | gaps])
      end)

    run = put_in(%{run | "samples" => samples}, ["samples", Access.at(9), "outcome"], "unknown")
    report = evaluate(run, policy([{"gte", 1}]))
    assert report["status"] == "inconclusive"
    assert [%{"code" => "unknown_oracle", "trial" => 10} | _] = report["gaps"]
    assert length(report["gaps"]) == 32
    assert report["omitted_gaps"] == 9
    assert byte_size(Jason.encode!(report)) < 65_536
  end

  test "independent medians permit a slower baseline without applying candidate budgets to it" do
    before = series([180_000, 170_000, 190_000])

    after_run = %{
      series([78_000, 80_000, 81_000])
      | "runtime_id" => "ri_" <> String.duplicate("f", 32)
    }

    policy =
      policy([{"lte", 100_000}, {"delta_lte", -100_000}, {"change_bp_lte", -2000}])
      |> put_in(["checks", Access.all(), "reduce"], "median")

    report = compare(before, after_run, policy)
    assert report["status"] == "pass"

    for row <- report["checks"] do
      assert row["baseline"] == 180_000
      assert row["candidate"] == 80_000
      assert row["delta"] == -100_000
      assert Enum.map(row["refs"], & &1["trial"]) == [1, 1, 2, 2]
    end
  end

  test "a large comparison includes decisions from gaps outside the display limit" do
    codes = fixture("run.schema")["definitions"]["gap"]["properties"]["code"]["enum"]
    run = series(Enum.to_list(1..10))
    before = stress_run(run, codes -- ["exceptional_root"])
    after_run = stress_run(run, ["exceptional_root"])

    checks =
      for n <- 1..16 do
        %{
          "id" => String.pad_leading(to_string(n), 64, "a"),
          "metric" => "live_view.handler",
          "test" => "change_bp_lte",
          "limit" => -@max,
          "reduce" => "max"
        }
      end

    assert byte_size(Jason.encode!(before)) in 65_537..262_144
    report = compare(before, after_run, %{budgets() | "checks" => checks})
    assert report["exit_code"] == 1
    assert report["gate"]["candidate"] == "fail"
    assert length(report["gaps"]) == 32
    assert Enum.all?(report["gaps"], &(&1["side"] == "baseline"))
    assert report["omitted_gaps"] > 0
    assert byte_size(Jason.encode!(report)) < 65_536
  end

  defp stress_run(run, codes) do
    samples =
      for {sample, n} <- Enum.with_index(run["samples"], 1) do
        gaps =
          for code <- codes, do: gap(n, code, ["workload", "comparison" | MetricRegistry.names()])

        metrics = Map.new(sample["metrics"], fn {key, m} -> {key, %{m | "value" => nil}} end)
        %{sample | "root_id" => nil, "root_event_id" => nil, "metrics" => metrics, "gaps" => gaps}
      end

    %{run | "samples" => samples}
  end

  test "rejects unknown, duplicate, relative or out-of-bounds assertion requirements" do
    first = hd(budgets()["checks"])
    checks = for n <- 1..16, do: %{first | "id" => String.pad_leading(to_string(n), 64, "a")}
    assert evaluate(base(), %{budgets() | "checks" => checks})["exit_code"] == 0

    for invalid <- [
          nil,
          %{},
          %{"checks" => []},
          fixture("invalid/unknown_metric.policy"),
          fixture("compare.policy"),
          Map.put(budgets(), "extra", 0),
          %{budgets() | "checks" => []},
          %{budgets() | "checks" => [first | checks]},
          %{budgets() | "checks" => [first, %{first | "limit" => 1}]}
        ] do
      assert {:error, :invalid_policy} = Evaluator.evaluate(:assert, nil, base(), invalid, @now)
    end

    for {key, value} <- [
          {"id", "private\n"},
          {"id", String.duplicate("a", 65)},
          {"reduce", "mean"},
          {"test", "delta_lte"},
          {"test", "script"},
          {"limit", 1.0},
          {"limit", -1},
          {"limit", @max + 1},
          {"secret", "canary"}
        ] do
      policy = %{budgets() | "checks" => [Map.put(first, key, value)]}
      assert {:error, :invalid_policy} = Evaluator.evaluate(:assert, nil, base(), policy, @now)
    end
  end

  test "recomputed digests cannot legitimize corrupt or inconsistent runs" do
    run = base()
    first = ["samples", Access.at(0)]
    metric = first ++ ["metrics", "db.queries"]

    for {path, value} <- [
          {["schema"], "gb.runtime.run.v2"},
          {["runtime_id"], "ri_bad"},
          {["build_id"], String.duplicate("x", 129)},
          {["workload", "version"], 1.0},
          {["workload", "trials"], 2},
          {["workload", "warmups"], 11},
          {["workload", "concurrency"], 2},
          {["workload", "root", "event"], "save*"},
          {["environment", "capture", "repos"], ["Repo", "Repo"]},
          {["frozen_at"], "2026-02-30T01:02:03.000000Z"},
          {first ++ ["revision"], nil},
          {first ++ ["ended_at"], "2025-01-01T00:00:00.000000Z"},
          {first ++ ["root_id"], nil},
          {first ++ ["observation_id"], nil},
          {first ++ ["outcome"], "pass"},
          {first ++ ["gaps"], [gap(2, "dropped", ["workload"])]},
          {first ++ ["gaps"], [gap(1, "canary", ["workload"])]},
          {first ++ ["gaps"], [gap(1, "dropped", ["db.queries"])]},
          {first ++ ["metrics", "observation.roots", "value"], 2},
          {metric ++ ["value"], nil},
          {metric ++ ["value"], 0},
          {metric ++ ["value"], @max + 1},
          {metric ++ ["value"], 4.0},
          {metric ++ ["unit"], "us"},
          {metric ++ ["omitted_refs"], -1},
          {metric ++ ["refs"], [nil]},
          {metric ++ ["refs"],
           List.duplicate(%{"kind" => "event", "id" => hd(run["samples"])["root_event_id"]}, 3)},
          {metric ++ ["sql"], "private"}
        ] do
      assert {:error, :invalid_run} = Evaluator.validate_run(sign(put_in(run, path, value)))
    end

    assert {:error, :invalid_run} = Evaluator.evaluate(:compare, nil, base(), budgets(), @now)
    assert {:error, :invalid_run} = Evaluator.evaluate(:assert, base(), base(), budgets(), @now)
  end

  test "rejects duplicate observations, mixed epochs, excessive trial counts and oversized runs" do
    run = series([1, 2])
    first = hd(run["samples"])["observation_id"]
    different_epoch = "obs_" <> String.duplicate("f", 32) <> "_" <> String.duplicate("1", 32)

    for id <- [first, different_epoch] do
      invalid = put_in(run, ["samples", Access.at(1), "observation_id"], id)
      assert {:error, :invalid_run} = Evaluator.validate_run(sign(invalid))
    end

    assert {:error, :invalid_run} = Evaluator.validate_run(sign(series(Enum.to_list(1..11))))
    gaps = List.duplicate(gap(1, "unknown_coverage", ["workload"]), 4000)
    huge = sign(put_in(base(), ["samples", Access.at(0), "gaps"], gaps))
    assert byte_size(Jason.encode!(huge)) > 262_144
    assert {:error, :invalid_run} = Evaluator.validate_run(huge)
  end

  defp policy(tests) do
    checks =
      for {test, limit} <- tests,
          do: %{
            "id" => test,
            "metric" => "live_view.handler",
            "reduce" => "max",
            "test" => test,
            "limit" => limit
          }

    %{budgets() | "checks" => checks}
  end

  defp median_policy,
    do: put_in(policy([{"lte", 30}]), ["checks", Access.at(0), "reduce"], "median")

  defp duration(run, n),
    do: put_in(run, ["samples", Access.at(0), "metrics", "live_view.handler", "value"], n)

  defp gap(trial, code, affects),
    do: %{"trial" => trial, "code" => code, "affects" => affects, "lost" => nil}

  defp series(values) do
    run = base()

    samples =
      for {value, n} <- Enum.with_index(values, 1) do
        sample = hd(duration(run, value)["samples"])
        suffix = String.pad_leading(to_string(n), 32, "0")
        start = DateTime.add(~U[2026-12-13 15:00:00.000000Z], n)

        %{
          sample
          | "observation_id" => "obs_" <> String.duplicate("0", 31) <> "1_" <> suffix,
            "revision" => "rev_" <> suffix,
            "started_at" => DateTime.to_iso8601(start),
            "ended_at" => DateTime.to_iso8601(DateTime.add(start, value, :microsecond))
        }
      end

    put_in(%{run | "samples" => samples}, ["workload", "trials"], length(values))
  end

  defp variant_run(variant) do
    sample = hd(base()["samples"])
    affected = Enum.flat_map(variant["gaps"], & &1["affects"])

    metrics =
      Map.new(sample["metrics"], fn {name, metric} ->
        value =
          unless name in affected, do: Map.get(variant["values"] || %{}, name, metric["value"])

        {name, %{metric | "value" => value}}
      end)

    updated = %{
      sample
      | "metrics" => metrics,
        "gaps" => variant["gaps"],
        "outcome" => variant["outcome"]
    }

    root =
      if metrics["observation.roots"]["value"] == 1,
        do: updated,
        else: %{updated | "root_id" => nil, "root_event_id" => nil}

    %{base() | "samples" => [root]}
  end

  defp ids(report, status),
    do: for(row <- report["checks"], row["status"] == status, do: row["id"])

  defp fixture(name),
    do: @fixtures |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()

  defp base, do: fixture("save.run")
  defp candidate, do: fixture("candidate.run")
  defp budgets, do: fixture("save.policy")
  defp sign(run), do: Map.put(run, "run_id", Evaluator.run_id(run))

  defp evaluate(run, policy \\ budgets()) do
    assert {:ok, report} = Evaluator.evaluate(:assert, nil, sign(run), policy, @now)
    report
  end

  defp compare(b, c, policy \\ budgets()) do
    assert {:ok, report} = Evaluator.evaluate(:compare, sign(b), sign(c), policy, @now)
    report
  end
end
