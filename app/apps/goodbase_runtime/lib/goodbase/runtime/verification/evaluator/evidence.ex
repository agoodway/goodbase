defmodule GoodBase.Runtime.Verification.Evaluator.Evidence do
  @moduledoc """
  Resolves workload evidence and scoped exclusions before any aggregation or clipping.
  """

  alias GoodBase.Runtime.Verification.MetricRegistry

  @timings ~w(live_view.handler db.total)
  @incomplete ~w(active aborted timed_out expired missing_trial unpinned_revision)
  @unclosed ~w(missing_start missing_stop)
  @all ["workload" | MetricRegistry.names()]

  @doc "Collects scoped gaps and checks whether the two workloads support arithmetic."
  @spec prepare(map() | nil, map(), [map()]) :: map()
  def prepare(baseline, candidate, checks) do
    sides =
      if baseline,
        do: [{"baseline", baseline}, {"candidate", candidate}],
        else: [{"candidate", candidate}]

    required = ["workload", "observation.roots" | Enum.map(checks, & &1["metric"])]

    gaps =
      sides
      |> Enum.flat_map(&side_gaps/1)
      |> Kernel.++(comparison_gaps(baseline, candidate))
      |> Enum.uniq_by(&gap_key/1)
      |> Enum.sort_by(&order(&1, required, baseline != nil))

    gate = gate(sides, gaps)
    blocked = gate["baseline"] in ~w(fail inconclusive) or Enum.any?(gaps, &blocks_comparison?/1)
    %{sides: sides, gaps: gaps, gate: gate, comparable: not is_nil(baseline) and not blocked}
  end

  defp gap_key(gap), do: {gap["side"], gap["trial"] || 0, gap["code"], Enum.sort(gap["affects"])}

  defp order(gap, required, compare?) do
    needed =
      Enum.any?(gap["affects"], &(&1 in required)) or (compare? and blocks_comparison?(gap))

    {not needed, gap_key(gap)}
  end

  defp blocks_comparison?(gap),
    do: "comparison" in gap["affects"] and gap["code"] != "build_unavailable"

  defp comparison_gaps(nil, _), do: []

  defp comparison_gaps(b, c) do
    if b["workload"] == c["workload"] and b["environment"] == c["environment"] and
         not overlap?(b, c) do
      []
    else
      [Map.put(gap(nil, "not_comparable", ["comparison"]), "side", "candidate")]
    end
  end

  defp overlap?(b, c) do
    ids = for s <- b["samples"], id = s["observation_id"], do: id
    b["runtime_id"] == c["runtime_id"] and Enum.any?(c["samples"], &(&1["observation_id"] in ids))
  end

  defp side_gaps({side, run}) do
    samples = Enum.with_index(run["samples"], 1)
    supplied = Enum.flat_map(samples, fn {sample, _} -> sample["gaps"] end)
    inferred = Enum.flat_map(samples, &inferred_gaps/1) ++ metadata_gaps(run)
    Enum.map(supplied ++ inferred, &Map.put(&1, "side", side))
  end

  defp metadata_gaps(run) do
    capture = run["environment"]["capture"]

    trace =
      case capture["trace"] do
        "off" -> []
        "on" -> [gap(nil, "trace_active", @timings)]
        _ -> [gap(nil, "trace_unknown", @timings)]
      end

    trace ++
      if_missing(run["environment"], "not_comparable", ["comparison"]) ++
      if_missing(run["build_id"], "build_unavailable", ["comparison"]) ++
      if_missing(capture["equality"], "equality_denied", ["db.repeat"])
  end

  defp if_missing(value, code, affects), do: if(value, do: [], else: [gap(nil, code, affects)])

  defp inferred_gaps({sample, n}) do
    oracle =
      if sample["outcome"] == "unknown", do: [gap(n, "unknown_oracle", ["workload"])], else: []

    unsupported =
      for {name, metric} <- sample["metrics"],
          {:ok, definition} = MetricRegistry.fetch(name),
          definition.semantics != metric["semantics"],
          do: gap(n, "unsupported_metric", dependencies(name))

    oracle ++ unsupported ++ Enum.flat_map(sample["gaps"], &implied_scope/1)
  end

  defp dependencies("observation.roots"), do: @all
  defp dependencies("db.queries"), do: ~w(db.queries db.total db.repeat)
  defp dependencies(name), do: [name]

  defp implied_scope(%{"code" => code, "trial" => n, "affects" => affects}) do
    targets =
      cond do
        code in @incomplete -> @all
        code in @unclosed or code == "exceptional_root" -> ["workload", "live_view.handler"]
        code in ~w(trace_unknown trace_active) -> @timings
        true -> []
      end

    case targets -- affects do
      [] -> []
      missing -> [gap(n, code, missing)]
    end
  end

  defp gap(trial, code, affects),
    do: %{"trial" => trial, "code" => code, "affects" => affects, "lost" => nil}

  defp gate(sides, gaps) do
    Enum.reduce(sides, %{"baseline" => nil, "reasons" => []}, fn {side, run}, acc ->
      failures =
        for {sample, n} <- Enum.with_index(run["samples"], 1),
            code <- failures(sample, side, n, gaps),
            do: %{"side" => side, "trial" => n, "code" => code}

      reasons =
        gaps
        |> Enum.filter(&(&1["side"] == side and gate_gap?(&1)))
        |> Enum.uniq_by(& &1["trial"])
        |> Enum.map(&Map.take(&1, ~w(side trial code)))

      status = gate_status(failures, reasons)

      acc
      |> Map.put(side, status)
      |> Map.update!("reasons", &Enum.uniq(&1 ++ failures ++ reasons))
    end)
  end

  defp gate_gap?(gap), do: "workload" in gap["affects"] or "observation.roots" in gap["affects"]

  defp gate_status([_ | _], _), do: "fail"
  defp gate_status([], [_ | _]), do: "inconclusive"
  defp gate_status([], []), do: "pass"

  defp failures(sample, side, n, gaps) do
    roots = sample["metrics"]["observation.roots"]["value"]
    scoped = Enum.filter(gaps, &(&1["side"] == side and &1["trial"] in [nil, n]))
    failed = sample["outcome"] == "failed"
    exceptional = Enum.any?(scoped, &(&1["code"] == "exceptional_root"))
    wrong_count = roots != 1 and not Enum.any?(scoped, &("observation.roots" in &1["affects"]))

    for {true, code} <- [
          {failed, "oracle_failed"},
          {exceptional, "exceptional_root"},
          {wrong_count, "no_unique_root"}
        ],
        do: code
  end
end
