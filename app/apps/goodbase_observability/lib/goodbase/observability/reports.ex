defmodule GoodBase.Observability.Reports do
  @moduledoc "Aggregates observed minute rows across collectors and boots."
  alias GoodBase.Observability.Histogram

  @doc """
  Summarizes one metric, subject and revision in histogram layout 1.

  `failure_rate` is a fraction or `:no_denominator`. Both `all_latency` and
  `success_latency` use only timed attempts. Percentiles and maxima are bin
  bounds, not exact durations; `:over_80s` denotes overflow and `nil` no data.
  """
  @spec summarize([map()]) :: {:ok, map()} | {:error, :incompatible_rows}
  def summarize(rows) do
    if compatible?(rows) do
      counts =
        Enum.reduce(rows, %{}, fn row, acc ->
          Map.update(acc, row.outcome, row.count, &(&1 + row.count))
        end)

      failures = Map.get(counts, "failed", 0) + Map.get(counts, "exception", 0)
      eligible = failures + Map.get(counts, "success", 0)

      {:ok,
       %{
         attempts: Enum.sum(Map.values(counts)),
         by_outcome: counts,
         failures: failures,
         eligible: eligible,
         failure_rate: if(eligible == 0, do: :no_denominator, else: failures / eligible),
         all_latency: latency(rows),
         success_latency: latency(Enum.filter(rows, &(&1.outcome == "success")))
       }}
    else
      {:error, :incompatible_rows}
    end
  end

  defp compatible?([]), do: true

  defp compatible?([first | _] = rows) do
    Enum.all?(rows, fn row ->
      row.metric == first.metric and row.subject == first.subject and
        row.revision == first.revision and row.layout == 1 and length(row.bins) == 61
    end)
  end

  defp latency(rows) do
    count = Enum.sum_by(rows, & &1.timed_count)
    sum = Enum.sum_by(rows, & &1.sum_us)

    cumulative =
      rows
      |> Enum.reduce(List.duplicate(0, 61), fn row, acc -> Enum.zip_with(acc, row.bins, &+/2) end)
      |> Enum.scan(&+/2)

    %{
      timed_count: count,
      sum_us: sum,
      mean_us: if(count > 0, do: sum / count),
      p50_us: percentile(cumulative, count, 50),
      p95_us: percentile(cumulative, count, 95),
      p99_us: percentile(cumulative, count, 99),
      max_us: percentile(cumulative, count, 100)
    }
  end

  defp percentile(_, 0, _), do: nil

  defp percentile(cumulative, count, percent) do
    rank = div(count * percent + 99, 100)
    cumulative |> Enum.find_index(&(&1 >= rank)) |> Histogram.bound()
  end
end
