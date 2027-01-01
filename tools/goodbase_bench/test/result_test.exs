defmodule GoodBaseBench.ResultTest do
  use ExUnit.Case, async: true

  alias GoodBaseBench.Result

  @check %{"id" => "events.lost", "scope" => "query/units_1", "status" => "pass"}
  @point %{
    "scenario" => "query",
    "input" => "units_1",
    "metric" => "reductions",
    "unit" => "reductions",
    "statistic" => "average",
    "value" => 8,
    "n" => 3,
    "sample_unit" => "call"
  }
  @run %{
    "revision" => "abc",
    "profile" => "runtime.smoke",
    "environment" => %{
      "dependencies" => %{"benchee" => "1.5.1", "statistex" => "1.1.1"},
      "otp" => "27",
      "elixir" => "1.19.4",
      "arch" => "x86_64",
      "schedulers" => 8,
      "cpu_model" => "test"
    },
    "checks" => [@check],
    "measurements" => [@point]
  }

  @tag :tmp_dir
  test "the CLI refuses matching Runtime runs that both lack required evidence", %{tmp_dir: dir} do
    path = Path.join(dir, "partial.json")
    assert :ok = Result.write(path, @run)
    cli = Path.expand("../bin/bench.exs", __DIR__)

    assert {reason, 2} =
             System.cmd("elixir", [cli, "compare", path, path], stderr_to_stdout: true)

    assert reason =~ "missing check"
  end

  test "matches by identity despite reordering, revision and sample count changes" do
    second = %{@point | "statistic" => "p95", "value" => 0.0}
    base = %{@run | "measurements" => [@point, second]}

    candidate = %{
      @run
      | "revision" => "def",
        "measurements" => [
          %{second | "value" => 2},
          %{@point | "value" => 6, "n" => 7}
        ]
    }

    assert {:ok, [average, p95]} = Result.compare(base, candidate)

    assert %{
             "scenario" => "query",
             "input" => "units_1",
             "metric" => "reductions",
             "statistic" => "average",
             "absolute_delta" => -2,
             "percent" => -25.0
           } = average

    assert %{"statistic" => "p95", "absolute_delta" => 2.0, "percent" => nil} = p95
  end

  @tag :tmp_dir
  test "preserves failed evidence without comparing or overwriting it", %{tmp_dir: dir} do
    path = Path.join(dir, "run.json")
    failed = %{@run | "checks" => [%{@check | "status" => "fail"}]}
    assert :ok = Result.write(path, failed)
    assert {:error, _} = Result.write(path, @run)
    assert {:ok, ^failed} = Result.read(path)
    assert {:error, "failed check" <> _} = Result.compare(failed, @run)
    assert {:error, "failed check" <> _} = Result.compare(@run, failed)
  end

  @tag :tmp_dir
  test "refuses empty or malformed evidence on every path", %{tmp_dir: dir} do
    path = Path.join(dir, "run.json")
    assert {:error, _} = Result.read(path)

    for bad <- [
          nil,
          %{},
          Map.delete(@run, "revision"),
          %{@run | "environment" => %{}},
          %{@run | "checks" => []},
          %{@run | "measurements" => []},
          %{@run | "checks" => [%{@check | "status" => "skip"}]},
          %{@run | "measurements" => [%{@point | "value" => "8"}]}
        ] do
      assert {:error, _} = Result.write(path, bad)
      refute File.exists?(path)
      File.write!(path, JSON.encode!(bad))
      assert {:error, _} = Result.read(path)
      assert {:error, _} = Result.compare(bad, bad)
      File.rm!(path)
    end

    File.write!(path, "{")
    assert {:error, "invalid JSON" <> _} = Result.read(path)
  end

  test "sampled metrics require a unit and a positive sample count" do
    bare = Map.drop(@point, ~w(n sample_unit))

    for point <- [
          bare,
          Map.delete(@point, "n"),
          Map.delete(@point, "sample_unit"),
          %{@point | "n" => 0}
        ] do
      invalid = %{@run | "measurements" => [point]}
      assert {:error, "invalid measurement" <> _} = Result.compare(invalid, invalid)
    end

    count = %{bare | "metric" => "attempts", "statistic" => "accepted", "unit" => "count"}
    run = %{@run | "measurements" => [count]}
    assert {:ok, [_]} = Result.compare(run, run)
  end

  test "duplicates cannot be hidden by different values or units" do
    checks = %{@run | "checks" => [@check, @check]}
    points = %{@run | "measurements" => [@point, %{@point | "unit" => "other", "value" => 1}]}
    assert {:error, "duplicate check" <> _} = Result.compare(checks, @run)
    assert {:error, "duplicate measurement" <> _} = Result.compare(@run, points)
  end

  test "checks and measurements must match in both directions" do
    extra = %{@check | "scope" => "query/units_32"}
    checks = %{@run | "checks" => [@check, extra]}
    points = %{@run | "measurements" => [@point, %{@point | "input" => "units_32"}]}

    for more <- [checks, points] do
      assert {:error, "unmatched" <> reason} = Result.compare(more, @run)
      assert reason =~ "units_32"
      assert {:error, "unmatched" <> _} = Result.compare(@run, more)
    end
  end

  test "refuses different profiles, environments and measurement units" do
    for other <- [
          %{@run | "profile" => "runtime"},
          put_in(@run, ["environment", "schedulers"], 4),
          put_in(@run, ["environment", "dependencies", "benchee"], "1.6.0"),
          %{@run | "measurements" => [%{@point | "unit" => "bytes"}]},
          %{@run | "measurements" => [%{@point | "sample_unit" => "save"}]}
        ] do
      assert {:error, "incompatible" <> _} = Result.compare(@run, other)
    end
  end
end
