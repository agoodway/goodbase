defmodule GoodBaseBench.BencheeTest do
  use ExUnit.Case, async: true
  alias GoodBaseBench.Benchee

  test "converts latency but not allocation and refuses a missing phase" do
    data = %{
      samples: [1_000, 3_000],
      statistics: %{
        sample_size: 2,
        average: 2_000,
        ips: 500_000,
        percentiles: %{50 => 2_000, 95 => 3_000, 99 => 3_000}
      }
    }

    scenario = %{
      job_name: "work",
      input_name: "input",
      run_time_data: data,
      memory_usage_data: data,
      reductions_data: data
    }

    points = Benchee.measurements(scenario)

    averages =
      for %{"statistic" => "average"} = p <- points, into: %{}, do: {p["metric"], p["value"]}

    assert averages == %{
             "latency" => 2,
             "allocation" => 2_000,
             "reductions" => 2_000,
             "throughput" => 500_000
           }

    assert_raise RuntimeError, ~r/no allocation samples/, fn ->
      Benchee.measurements(put_in(scenario.memory_usage_data.samples, []))
    end
  end

  test "net costs stay signed and require a control with matching sampling units" do
    control = %{
      "scenario" => "control",
      "metric" => "latency",
      "statistic" => "p99",
      "sample_unit" => "call",
      "value" => 3,
      "n" => 5
    }

    wrapper = %{control | "scenario" => "work", "value" => 1, "n" => 8}
    pairs = [{"work", "control"}]

    assert [%{"scenario" => "work.minus.control", "value" => -2, "n" => 5}] =
             Benchee.deltas([control, wrapper], pairs)

    assert_raise KeyError, fn ->
      Benchee.deltas([%{control | "sample_unit" => "batch"}, wrapper], pairs)
    end
  end
end
