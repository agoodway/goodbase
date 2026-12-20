defmodule GoodBase.Runtime.Diagnostics.Reducer.Facts do
  @moduledoc false

  alias GoodBase.Runtime.Verification.MetricRegistry

  @doc "Collects gaps affecting the selected span, database attribution, query equality and trace coverage separately."
  def coverage(cut, data, attribution, focus) do
    coverage = cut.coverage
    common = Enum.map(data.issues, &gap(Atom.to_string(&1)))

    common =
      if coverage.state != :covered and coverage.gaps == [],
        do: [gap("unknown_coverage") | common],
        else: common

    family = family(focus.start["kind"])
    source = common ++ losses(coverage, [:all, family]) ++ disabled(coverage, family)
    db = source ++ losses(coverage, [:db]) ++ disabled(coverage, :db)
    db = if attribution.discontinuity and db == [], do: [gap("unknown_coverage")], else: db
    db = if attribution.ambiguous, do: [gap("ambiguous_attribution") | db], else: db
    db = if is_nil(focus.stop), do: [gap("missing_stop") | db], else: db
    equality = if data.equality, do: losses(coverage, [:equality]), else: [gap("equality_denied")]
    %{source: source, db: db, equality: equality, trace: trace(coverage.trace)}
  end

  defp family("http.request"), do: :http
  defp family("job.perform"), do: :job
  defp family("async.work"), do: :async
  defp family("lv.render"), do: :render
  defp family(_), do: :lv

  defp disabled(coverage, family) do
    if family in coverage.enabled and family not in coverage.disabled,
      do: [],
      else: [gap("capture_disabled")]
  end

  defp losses(coverage, families) do
    for g <- coverage.gaps, g.family in families, do: gap(reason(g.reason), g.count)
  end

  defp reason(:source_disabled), do: "capture_disabled"
  defp reason(:reconciliation_incomplete), do: "scan_limit"
  defp reason(:root_start_missing), do: "missing_start"
  defp reason(:open_span), do: "missing_stop"

  defp reason(reason) when reason in [:context_lost, :parent_missing, :mapping_lost],
    do: "untracked_child"

  defp reason(reason) when reason in [:pending_ingress, :prehistory_unknown],
    do: "unknown_coverage"

  defp reason(_), do: "dropped"

  defp trace(:clear), do: []
  defp trace(:active), do: [gap("trace_active")]
  defp trace(_), do: [gap("trace_unknown")]

  @doc "Builds handler and database facts from the full findings, leaving values with coverage gaps as `nil`."
  def metrics(focus, owners, db, findings, coverage) do
    queries = Enum.flat_map(owners, & &1.queries)
    refs = Enum.map(queries, &event_ref/1)
    population = if coverage.db == [], do: length(queries)
    total = db["total_us"]
    timing = if total["missing"] > 0, do: [gap("missing_duration")], else: []

    %{
      "live_view.handler" => handler(focus, coverage),
      "db.queries" =>
        fact("db.queries", length(queries), population, length(queries), coverage.db, refs),
      "db.total" =>
        fact(
          "db.total",
          total["sum"],
          population,
          total["samples"],
          coverage.db ++ timing ++ coverage.trace,
          refs
        ),
      "db.repeat" => repeat(owners, findings, coverage)
    }
  end

  defp handler(%{start: start, stop: stop}, coverage) do
    duration = stop["duration_us"]

    gaps =
      cond do
        start["kind"] not in ~w(lv.event lv.component_event) -> [gap("unsupported_metric")]
        is_nil(stop) -> [gap("missing_stop")]
        stop["phase"] == "exception" -> [gap("exceptional_root")]
        not is_integer(duration) or duration < 0 -> [gap("missing_duration")]
        true -> []
      end

    refs = for e <- [start, stop], e != nil, do: event_ref(e)

    fact(
      "live_view.handler",
      duration,
      1,
      if(gaps == [], do: 1, else: 0),
      gaps ++ coverage.source ++ coverage.trace,
      refs
    )
  end

  defp repeat(owners, findings, coverage) do
    ids = MapSet.new(owners, & &1.id)

    groups =
      Enum.filter(findings, &(&1["code"] == "db.repeat" and MapSet.member?(ids, &1["owner"])))

    refs =
      Enum.flat_map(groups, fn f ->
        [%{"kind" => "event", "id" => hd(f["evidence"])}, %{"kind" => "finding", "id" => f["id"]}]
      end)

    eligible = Enum.sum_by(owners, & &1.population)
    samples = Enum.sum_by(owners, & &1.samples)
    unknown = Enum.any?(owners, & &1.unknown)
    population = if coverage.db == [] and not unknown, do: eligible

    gaps =
      cond do
        Enum.any?(owners, & &1.overflow) -> [gap("scan_limit")]
        unknown -> [gap("unknown_coverage")]
        samples != eligible -> [gap("equality_denied")]
        true -> []
      end

    fact(
      "db.repeat",
      length(groups),
      population,
      samples,
      gaps ++ coverage.db ++ coverage.equality,
      refs
    )
  end

  defp fact(name, value, population, samples, gaps, refs) do
    {:ok, definition} = MetricRegistry.fetch(name)
    refs = refs |> Enum.uniq() |> Enum.sort_by(&{&1["kind"], &1["id"]})

    gaps =
      if is_integer(value) and value > 9_007_199_254_740_991,
        do: [gap("unknown_coverage") | gaps],
        else: gaps

    %{
      "unit" => definition.unit,
      "semantics" => definition.semantics,
      "value" => if(gaps == [], do: value),
      "population" => population,
      "samples" => samples,
      "gaps" => Enum.sort(Enum.uniq(gaps)),
      "refs" => Enum.take(refs, 2),
      "omitted_refs" => max(length(refs) - 2, 0)
    }
  end

  defp gap(code, lost \\ nil), do: %{"code" => code, "lost" => lost}
  defp event_ref(e), do: %{"kind" => "event", "id" => e["event_id"]}
end
