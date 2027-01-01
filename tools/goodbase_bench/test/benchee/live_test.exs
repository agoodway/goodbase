defmodule GoodBaseBench.Benchee.LiveTest do
  use ExUnit.Case, async: false

  if System.get_env("GOODBASE_BENCH_LIVE") != "1",
    do: @moduletag(skip: "set GOODBASE_BENCH_LIVE=1")

  @moduletag :tmp_dir
  @moduletag timeout: 900_000
  @tool Path.expand("../..", __DIR__)
  @cli Path.join(@tool, "bin/bench.exs")

  test "core and collector from separate VMs combine without identity collisions", %{tmp_dir: dir} do
    run = run("all", dir, [{"GOODBASE_EXCLUDE_APPS", "goodbase_search"}])
    checks = run["checks"]
    points = run["measurements"]
    assert length(checks) == 44
    assert Enum.any?(checks, &(&1["scope"] == "core/before"))

    for count <- [1, 32] do
      scope = "measured/operations_#{count}"
      assert Enum.any?(checks, &(&1["id"] == "catalog.observed" and &1["scope"] == scope))
    end

    assert length(points) == 330
    assert Enum.uniq_by(checks, &{&1["id"], &1["scope"]}) == checks
    assert Enum.uniq_by(points, &Map.take(&1, ~w(scenario input metric statistic))) == points

    partial = Path.join(dir, "partial.json")
    core = Enum.reject(points, &String.starts_with?(&1["scenario"], "collector_"))
    :ok = GoodBaseBench.Result.write(partial, %{run | "measurements" => core})

    assert {reason, 2} =
             System.cmd("elixir", [@cli, "compare", partial, partial], stderr_to_stdout: true)

    assert reason =~ "collector_attached"
  end

  test "handler samples carry the ID pool and the writer finishes each save", %{tmp_dir: dir} do
    output = Path.join(dir, "runtime.json")
    {log, exit} = System.cmd("elixir", [@cli, "check", "--out", output], stderr_to_stdout: true)
    assert {:ok, run} = GoodBaseBench.Result.read(output)
    assert %{"exit_code" => ^exit, "verdict" => verdict, "points" => limits} = run["budget"]
    assert log =~ "Runtime budget: #{verdict}"
    assert length(limits) == 39
    assert Enum.all?(run["checks"], &(&1["status"] == "pass")), log
    assert length(run["checks"]) == 243

    for input <- ~w(valid_ok.operations_1 valid_ok.operations_32),
        scenario <- ~w(collector_handle_event_only collector_attached.minus.collector_bare) do
      assert [%{"metric" => "reductions", "measured" => measured}] =
               Enum.filter(limits, &(&1["scenario"] == scenario and &1["input"] == input))

      assert is_number(measured)
    end

    for input <- ~w(units_1 units_10 units_32) do
      points = Enum.filter(run["measurements"], &(&1["input"] == input))
      # Only one call in eight draws a new pool. A fresh pool per call flattens the tail.
      assert value(points, "callback_start", "reductions", "p50") <
               value(points, "callback_start", "reductions", "p99")

      for handler <- ~w(callback_start operation_start query operation_stop callback_stop),
          metric <- ~w(allocation reductions) do
        raw = value(points, handler, metric, "average")
        control = value(points, "control", metric, "average")
        assert value(points, handler <> ".minus.control", metric, "average") == raw - control
      end

      for writer <- ~w(writer_commit writer_seal) do
        assert value(points, writer, "reductions", "average") > 0

        assert Enum.any?(
                 points,
                 &(&1["scenario"] == writer and &1["sample_unit"] == "save" and &1["n"] == 2_000)
               )
      end
    end

    expensive =
      for p <- run["measurements"] do
        case p do
          %{
            "scenario" => "query.minus.control",
            "input" => "units_32",
            "metric" => "reductions",
            "statistic" => "average"
          } ->
            %{p | "value" => 1_000_000}

          %{
            "scenario" => "collector_handle_event_only",
            "input" => "valid_ok.operations_32",
            "metric" => "reductions",
            "statistic" => "average"
          } ->
            %{p | "value" => 1_000_000}

          _ ->
            p
        end
      end

    # Each worker returns its own set's part, in the order the check combines them.
    worker = Path.join(dir, "worker")
    {runtime, collector} = Enum.split(run["checks"], 209)

    {own, observed} =
      Enum.split_with(expensive, &(not String.starts_with?(&1["scenario"], "collector_")))

    for {set, checks, points} <- [{"runtime", runtime, own}, {"collector", collector, observed}] do
      part = %{Map.delete(run, "budget") | "checks" => checks, "measurements" => points}
      :ok = GoodBaseBench.Result.write("#{worker}.#{set}", part)
    end

    env = shim(dir, ~S(cp "$WORKER.$4" "$7"))
    failed = Path.join(dir, "failed.json")

    assert {_, 1} =
             System.cmd("elixir", [@cli, "check", "--out", failed],
               env: [{"WORKER", worker} | env],
               stderr_to_stdout: true
             )

    assert {:ok, saved} = GoodBaseBench.Result.read(failed)
    assert saved["checks"] == run["checks"]
    assert %{"verdict" => "fail", "exit_code" => 1, "failures" => failures} = saved["budget"]

    for field <-
          ~w(query.minus.control/units_32 collector_handle_event_only/valid_ok.operations_32) do
      assert Enum.any?(
               failures,
               &(&1["code"] == "budget.exceeded" and &1["field"] == field <> "/reductions")
             )
    end

    assert 2 ==
             Enum.count(
               saved["budget"]["points"],
               &(&1["measured"] == 1_000_000 and &1["status"] == "over")
             )
  end

  test "an unexpected subscriber fails the core worker checks and blocks comparison", %{
    tmp_dir: dir
  } do
    hook = Path.join(dir, "hook.exs")

    File.write!(hook, """
    Application.ensure_all_started(:telemetry)
    :telemetry.attach(:extra, [:goodbase, :operation, :stop], fn _, _, _, _ -> :ok end, nil)
    """)

    env = shim(dir, ~S(exec "$MIX_BIN" run --no-start -r "$HOOK" "${@:3}"))
    path = Path.join(dir, "failed.json")

    assert {_, 1} =
             System.cmd("elixir", [@cli, "core", "--out", path],
               env: [{"HOOK", hook} | env],
               stderr_to_stdout: true
             )

    assert {:ok, run} = GoodBaseBench.Result.read(path)

    assert %{"id" => "handlers.none", "scope" => "core/before", "status" => "fail"} in run[
             "checks"
           ]

    assert {_, 2} = System.cmd("elixir", [@cli, "compare", path, path], stderr_to_stdout: true)
  end

  test "sparse and immediate starts have separate counts and percentiles", %{tmp_dir: dir} do
    points = run("runtime_sparse", dir)["measurements"]

    for name <- ~w(callback_start_sparse callback_start_warm) do
      assert value(points, name, "attempts", "accepted") == 32
      assert value(points, name, "attempts", "rejected") == 0

      assert value(points, name, "over_root_limit", "share") ==
               100 * value(points, name, "over_root_limit", "count") / 32

      for metric <- ~w(latency idle_before_start), stat <- ~w(p50 p95 p99) do
        assert is_number(value(points, name, metric, stat))
      end
    end
  end

  defp value(points, name, metric, stat) do
    [value] =
      for %{"scenario" => ^name, "metric" => ^metric, "statistic" => ^stat, "value" => v} <-
            points,
          do: v

    value
  end

  defp shim(dir, command) do
    path = Path.join(dir, "mix")
    File.write!(path, "#!/usr/bin/env bash\n" <> command)
    File.chmod!(path, 0o700)

    [
      {"PATH", dir <> ":" <> System.fetch_env!("PATH")},
      {"MIX_BIN", System.find_executable("mix")}
    ]
  end

  defp run(set, dir, env \\ []) do
    output = Path.join(dir, set <> ".json")

    {log, exit} =
      System.cmd("elixir", [@cli, set, "--out", output], env: env, stderr_to_stdout: true)

    assert exit == 0, log
    run = output |> File.read!() |> JSON.decode!()
    assert run["profile"] == set <> ".smoke"
    assert Enum.all?(run["checks"], &(&1["status"] == "pass")), log
    run
  end
end
