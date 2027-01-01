defmodule GoodBase.Observability.Comparison do
  @moduledoc "Matched build comparisons for one observed operation."
  alias GoodBase.Observability.Summary

  @minimum 100

  @doc """
  Takes Summary options, including `:operation`, with two distinct `:builds` in
  left-to-right order.
  `:concurrent` matches complete minutes with eligible attempts on both builds.
  `:before_after` requires the UTC `:boundary` halfway through the window and
  pairs complete, single-build minutes equidistant from that boundary.

  `:reports` and `:points` retain all observations. `:comparison` reports
  matched minutes per build and right-minus-left deltas. A non-nil `:reason`
  explains missing deltas; low timed volume or overflow suppress only p95.
  `:p95_delta_us` compares histogram upper bounds, not exact percentiles.
  Only the two minutes touching a manual boundary can be partial, and only
  when every expected node reported and no other evidence indicates loss.
  """
  @spec run(term(), keyword()) :: {:ok, map()} | {:error, atom()}
  def run(scope, opts) do
    with {:ok, summary} <- Summary.compare(scope, opts) do
      {population, summary} = Map.split(summary, [:matched, :minutes])
      {:ok, Map.put(summary, :comparison, compare(summary, population))}
    end
  end

  defp compare(%{reports: nil, service: reason}, _) do
    %{minutes: 0, left: nil, right: nil, reason: reason, failure_delta: nil, p95_delta_us: nil}
  end

  defp compare(%{builds: [a, b]} = summary, population) do
    left = population.matched[a]
    right = population.matched[b]
    reason = suppression(summary, population) || volume(left, right)

    %{
      minutes: population.minutes,
      left: left,
      right: right,
      reason: reason,
      failure_delta:
        if(reason in [nil, :low_timed_volume, :p95_overflow],
          do: right.failure_rate - left.failure_rate
        ),
      p95_delta_us:
        if(is_nil(reason), do: right.success_latency.p95_us - left.success_latency.p95_us)
    }
  end

  defp suppression(summary, population) do
    cond do
      summary.service != :ready ->
        summary.service

      "unknown" in summary.builds ->
        :unknown_build

      Enum.any?(summary.reports, fn {_, report} -> Map.has_key?(report.by_outcome, "unknown") end) ->
        :unknown_outcome

      summary.coverage == :unknown ->
        :unknown_coverage

      not comparable_coverage?(summary) ->
        :partial_coverage

      population.minutes == 0 ->
        :no_overlap

      true ->
        nil
    end
  end

  defp comparable_coverage?(%{coverage: :complete}), do: true

  defp comparable_coverage?(%{mode: :before_after, boundary: boundary, gaps: [gap]}) do
    gap.reasons == [:partial] and DateTime.diff(boundary, gap.start, :minute) in 0..1 and
      DateTime.diff(gap.end, boundary, :minute) in 0..1
  end

  defp comparable_coverage?(_), do: false

  defp volume(left, right) do
    a = left.success_latency
    b = right.success_latency

    cond do
      min(left.eligible, right.eligible) < @minimum -> :low_volume
      min(a.timed_count, b.timed_count) < @minimum -> :low_timed_volume
      :over_80s in [a.p95_us, b.p95_us] -> :p95_overflow
      true -> nil
    end
  end
end
