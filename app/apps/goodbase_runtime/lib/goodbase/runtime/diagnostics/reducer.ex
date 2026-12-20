defmodule GoodBase.Runtime.Diagnostics.Reducer do
  @moduledoc """
  Pure local-v1 analysis of a sealed, authorized revision and committed rows.

  Pass the selected start event ID. Readers must pin the revision across the
  scan and mark an incomplete scan with `:scan_limit`. Private SELECT equality
  requires both the cut's enabled source and an explicit `equality: true` grant.
  Group ordinals are local to a single result. The four string-keyed metrics
  precede report limits and can be joined to SAMPLE's two observation facts.
  """

  alias GoodBase.Runtime.Diagnostics.Reducer.{Database, Evidence, Facts, Findings, Ownership}
  alias GoodBase.Runtime.Observation.{Event, Revision}

  @type option :: {:equality, boolean()} | {:scan_limit, boolean()}
  @type result ::
          {:ok, map()}
          | {:error, :observation_open | :recorder_restarted | :unknown_focus | :scan_limit}

  @doc "Returns untrimmed evidence for a single invocation, with exclusive owner breakdowns."
  @spec reduce(Revision.t(), [Event.t()], binary(), [option()]) :: result()
  def reduce(revision, rows, start_id, opts \\ [])

  def reduce(%Revision{cut: %{state: :sealed} = cut} = revision, rows, start_id, opts)
      when is_binary(start_id) do
    with {:ok, data} <- Evidence.read(revision, rows, opts),
         {:ok, focus} <- Evidence.select(data, cut, start_id) do
      attribution = Ownership.assign(data, focus)
      nearby = adjacent(Evidence.adjacent(cut, data, focus), data)

      owners =
        attribution.owners
        |> Enum.sort_by(&(&1.span != focus))
        |> Kernel.++(nearby)
        |> Database.group(data.keys)

      coverage = Facts.coverage(cut, data, attribution, focus)
      analyze(revision, focus, owners, attribution, coverage)
    end
  end

  def reduce(%Revision{cut: %{state: :sealed}}, _, _, _), do: {:error, :unknown_focus}
  def reduce(%Revision{}, _, _, _), do: {:error, :observation_open}

  @doc "Returns only the four diagnostic metric entries for the selected start."
  @spec facts(Revision.t(), [Event.t()], binary(), [option()]) :: result()
  def facts(revision, rows, start_id, opts \\ []) do
    with {:ok, result} <- reduce(revision, rows, start_id, opts), do: {:ok, result["metrics"]}
  end

  defp analyze(revision, focus, owners, attribution, coverage) do
    cut = revision.cut
    sync = Enum.filter(owners, &(&1.stage == "sync"))
    queries = Enum.flat_map(sync, & &1.queries)
    db = Database.summarize(queries)
    findings = Findings.evaluate(cut, owners, coverage.db != [])
    metrics = Facts.metrics(focus, sync, db, findings, coverage)
    breakdown = Enum.map(owners, &breakdown/1)
    renders = Enum.filter(breakdown, &(&1["kind"] == "lv.render"))
    incomplete = incomplete(metrics, cut, owners)

    {:ok,
     %{
       "runtime_id" => cut.runtime_id,
       "epoch" => cut.epoch,
       "revision" => revision.id,
       "observation_id" => cut.observation_id,
       "rules" => "local-v1",
       "root_id" => focus.start["root_id"],
       "root_event_id" => focus.start["event_id"],
       "focus" => Map.merge(span(focus), %{"db" => db, "by_repo" => Database.by_repo(queries)}),
       "repos" =>
         queries
         |> Enum.map(& &1["attrs"]["repo"])
         |> Enum.reject(&is_nil/1)
         |> Enum.uniq()
         |> Enum.sort(),
       "owners" => breakdown,
       "renders" => renders,
       "render_status" => render_status(renders, incomplete),
       "findings" => findings,
       "finding_counts" => Findings.counts(findings, incomplete),
       "suppressed" => Enum.count(findings, &Map.has_key?(&1, "suppressed")),
       "metrics" => metrics,
       "coverage" => coverage(revision, attribution, metrics),
       "orphaned" => Enum.map(attribution.orphaned, fn {_, s} -> span(s) end),
       "unattributed" => Database.summarize(attribution.unassigned)
     }}
  end

  defp render_status([_ | _], _), do: "observed"

  defp render_status([], incomplete) do
    if "live.render_slow" in incomplete, do: "unknown", else: "none_observed"
  end

  defp incomplete(metrics, cut, owners) do
    render =
      :render not in cut.coverage.enabled or :render in cut.coverage.disabled or
        Enum.any?(cut.coverage.gaps, &(&1.family in [:all, :render]))

    missing = Enum.any?(owners, &is_nil(&1.span.stop["duration_us"]))
    missing_db = is_nil(metrics["db.queries"]["value"])
    missing_repo = Enum.any?(owners, &unknown_repo?/1)

    for {code, true} <- [
          {"db.repeat", is_nil(metrics["db.repeat"]["value"])},
          {"db.volume", missing_db},
          {"db.pool_wait", missing_db or missing_repo},
          {"live.event_slow", missing or is_nil(metrics["live_view.handler"]["value"])},
          {"live.render_slow", missing or render},
          {"live.render_repeat", render or Enum.any?(owners, &unknown_render?/1)}
        ],
        do: code
  end

  defp unknown_repo?(owner), do: Enum.any?(owner.repos, &(&1["repo"] in [nil, "other"]))

  defp unknown_render?(%{stage: "adjacent"}), do: false

  defp unknown_render?(%{top_render: true, span: %{start: e}}),
    do: is_nil(Evidence.target(e)) or is_nil(e["attrs"]["force"])

  defp unknown_render?(_), do: false

  defp coverage(revision, attribution, metrics) do
    gaps = for {name, %{"gaps" => [_ | _] = gaps}} <- metrics, into: %{}, do: {name, gaps}
    capture = revision.cut.coverage
    complete = gaps == %{} and capture.state == :covered

    %{
      "status" => if(complete, do: "complete", else: "partial"),
      "gaps" => gaps,
      "source_gaps" => Enum.map(capture.gaps, &source_gap/1),
      "enabled" => capture.enabled,
      "disabled" => capture.disabled,
      "limitations" => capture.limitations,
      "missing" => if(revision.missing, do: Tuple.to_list(revision.missing)),
      "unattributed_queries" => length(attribution.unassigned)
    }
  end

  defp source_gap(%{interval_us: interval} = gap),
    do: %{gap | interval_us: Tuple.to_list(interval)}

  defp source_gap(gap), do: gap

  defp breakdown(%{stage: "adjacent"} = owner) do
    Map.merge(details(owner), %{"relation" => "adjacent", "link_confidence" => "low"})
  end

  defp breakdown(%{stage: "render"} = owner) do
    Map.merge(details(owner), %{"relation" => "parent", "link_confidence" => "high"})
  end

  defp breakdown(owner), do: details(owner)

  defp details(owner) do
    Map.merge(span(owner.span), %{
      "stage" => owner.stage,
      "db" => owner.db,
      "by_repo" => owner.repos,
      "groups" => owner.groups,
      "successful_selects" => owner.population,
      "grouped_selects" => owner.samples,
      "group_limit" => owner.overflow,
      "path" => owner.path,
      "query_ids" => Enum.map(owner.queries, & &1["event_id"])
    })
  end

  defp adjacent(nil, _), do: []

  defp adjacent(render, data) do
    for owner <- Ownership.assign(data, render).owners,
        owner.span == render,
        do: %{owner | stage: "adjacent"}
  end

  defp span(%{start: start, stop: stop}) do
    e = start || stop

    %{
      "event_id" => e["event_id"],
      "span_id" => e["span_id"],
      "root_id" => e["root_id"],
      "kind" => e["kind"],
      "module" => e["attrs"]["component"] || e["attrs"]["view"],
      "event" => e["attrs"]["event"],
      "at" => e["at"],
      "late" => e["late"],
      "outcome" => stop["phase"] || "open",
      "duration_us" => stop["duration_us"],
      "terminal_id" => stop["event_id"],
      "emitter_id" => e["emitter_id"],
      "view_id" => e["view_id"],
      "connected" => e["attrs"]["connected"],
      "seq" => e["seq"],
      "ended_at" => stop["at"],
      "flags" => Enum.uniq((start["flags"] || []) ++ (stop["flags"] || [])),
      "missing_start" => is_nil(start)
    }
  end
end
