defmodule GoodBase.Observability.ReportsTest do
  use ExUnit.Case, async: true
  alias GoodBase.Observability.{Histogram, Reports}

  @fixture Code.eval_file("fixtures/invitation_minutes.exs", __DIR__) |> elem(0)

  test "each finite bin includes its upper boundary" do
    assert Histogram.index(0) == 0

    for index <- 0..59 do
      base = Enum.at([100, 125, 160, 200, 250, 315, 400, 500, 630, 800], rem(index, 10))
      upper = base * Integer.pow(10, div(index, 10))
      assert Histogram.index(upper) == index
      assert Histogram.index(upper + 1) == index + 1
      assert Histogram.bound(index) == upper
    end
  end

  test "merges collectors before ranking and counts only eligible outcomes in the rate" do
    for {build, expected} <- @fixture.reports do
      collectors = for c <- @fixture.collectors, c.build == build, do: c.collector
      rows = Enum.filter(rows(@fixture.rows), &(&1.collector in collectors))
      assert {:ok, report} = Reports.summarize(rows)

      assert Map.take(report, [:attempts, :eligible, :failures]) ==
               Map.delete(expected, :success_p95_us)

      assert report.success_latency.p95_us == expected.success_p95_us
      assert report.failure_rate == expected.failures / expected.eligible

      if build == "new" do
        assert Float.round(report.failure_rate * 100, 2) == 5.26
        assert report.all_latency.max_us == :over_80s
        assert report.success_latency.max_us == 5_000_000
      end
    end
  end

  test "p50, p95, p99 and maximum use distinct cumulative ranks" do
    input = rows([{"a", :success, 100, 11_465, %{0 => 50, 1 => 45, 2 => 4, 3 => 1}}])

    assert {:ok, report} = Reports.summarize(input)
    assert %{p50_us: 100, p95_us: 125, p99_us: 160, max_us: 200} = report.success_latency
  end

  test "includes both boots on the same node and weights the mean by timed count" do
    restart = @fixture.restart
    assert {:ok, report} = Reports.summarize(rows(restart.rows))
    assert report.attempts == restart.expected.attempts
    assert report.by_outcome == %{"success" => 5}
    assert report.success_latency.p95_us == restart.expected.success_p95_us
    assert report.success_latency.mean_us == 60_400
  end

  test "fast rejections do not hide slow successes" do
    input =
      rows([{"a", :rejected, 96, 9_600, %{0 => 96}}, {"b", :success, 4, 20_000_000, %{47 => 4}}])

    assert {:ok, report} = Reports.summarize(input)
    assert report.all_latency.p95_us == 100
    assert report.success_latency.p95_us == 5_000_000
    assert report.by_outcome == %{"rejected" => 96, "success" => 4}
  end

  test "empty and ineligible windows have no denominator; untimed attempts do not affect latency" do
    assert {:ok, empty} = Reports.summarize([])
    assert empty.attempts == 0
    assert empty.failure_rate == :no_denominator
    assert empty.all_latency.mean_us == nil
    assert empty.all_latency.p95_us == nil
    assert empty.all_latency.max_us == nil

    [row] = rows([{"c", :unknown, 1, 80_000_001, %{60 => 1}}])
    assert {:ok, report} = Reports.summarize([%{row | count: 2}])
    assert report.attempts == 2
    assert report.failure_rate == :no_denominator
    assert report.all_latency.mean_us == 80_000_001
    assert report.all_latency.p95_us == :over_80s
    assert report.success_latency == empty.all_latency
  end

  test "refuses different metrics, subjects, revisions and layouts" do
    [row | _] = rows(@fixture.rows)

    for {key, value} <- [metric: "other", subject: "other", revision: 2, layout: 2, bins: []] do
      assert {:error, :incompatible_rows} = Reports.summarize([row, Map.put(row, key, value)])
    end
  end

  defp rows(sparse_rows) do
    for {collector, outcome, count, sum, bins} <- sparse_rows do
      %{
        metric: @fixture.metric,
        subject: @fixture.subject,
        revision: @fixture.revision,
        layout: @fixture.layout,
        collector: collector,
        outcome: Atom.to_string(outcome),
        count: count,
        timed_count: count,
        sum_us: sum,
        bins: Enum.map(0..60, &Map.get(bins, &1, 0))
      }
    end
  end
end
