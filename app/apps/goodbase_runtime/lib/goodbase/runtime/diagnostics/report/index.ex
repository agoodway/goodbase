defmodule GoodBase.Runtime.Diagnostics.Report.Index do
  @moduledoc false

  alias GoodBase.Runtime.Diagnostics.Reducer.{Database, Evidence, Facts, Findings, Ownership}
  alias GoodBase.Runtime.Diagnostics.Render.Relation

  @doc "Rank root invocations after pairing endpoints across the entire retained cut."
  def build(snapshot, opts, live \\ false) do
    cut = snapshot.revision.cut

    with {:ok, data} <- Evidence.read(snapshot.revision, snapshot.rows, opts) do
      roots = roots(data)
      adjacent = if live, do: adjacency(snapshot, data), else: %{}

      owners =
        for {focus, _, attribution} <- roots,
            attribution,
            owner <- attribution.owners,
            owner.span == focus,
            into: %{},
            do: {owner.id, owner}

      entries =
        for {focus, scoped, attribution} <- roots do
          nearby = owners[adjacent[focus.start["span_id"]]]
          entry(cut, scoped, focus, attribution, nearby)
        end

      rows = entries |> Enum.sort() |> Enum.map(&elem(&1, 1))
      queries = Enum.count(data.events, &(&1["kind"] == "db.query"))
      assigned = Enum.sum_by(entries, &elem(&1, 2))

      issues = Enum.uniq(data.issues ++ Enum.flat_map(entries, &elem(&1, 3)))
      {:ok, %{"invocations" => rows}, queries - assigned, issues}
    end
  end

  defp roots(data) do
    events = Enum.group_by(data.events, & &1["root_id"])
    spans = Enum.group_by(data.spans, fn {_, s} -> (s.start || s.stop)["root_id"] end)

    for {root, partition} <- spans, focus = unique_root(partition) do
      scoped = %{data | events: events[root], spans: Map.new(partition)}
      {focus, scoped, if(focus.start, do: Ownership.assign(scoped, focus))}
    end
  end

  defp adjacency(snapshot, data) do
    events = Enum.group_by(data.events, &{&1["emitter_id"], String.to_integer(&1["emitter_seq"])})
    rows = Map.new(snapshot.rows, &{&1.payload["event_id"], &1})
    revision = snapshot.revision

    for {id, %{start: %{"evidence" => "root"}, stop: %{"kind" => "lv.event"} = stop} = focus} <-
          data.spans,
        key = {stop["emitter_id"], String.to_integer(stop["emitter_seq"]) + 1},
        candidates = Map.get(events, key, []),
        render = Evidence.adjacent(revision.cut, %{data | events: candidates}, focus),
        Relation.classify(revision, endpoints(focus, rows), [endpoints(render, rows)]) ==
          {:adjacent, :low},
        into: %{},
        do: {id, render.start["span_id"]}
  end

  defp endpoints(span, rows), do: {rows[span.start["event_id"]], rows[span.stop["event_id"]]}

  defp unique_root(partition) do
    case for({_, s} <- partition, (s.start || s.stop)["evidence"] == "root", do: s) do
      [focus] -> focus
      _ -> nil
    end
  end

  defp entry(cut, data, focus, attribution, nearby) do
    event = focus.start || focus.stop
    {findings, statements, assigned, issues} = analyze(cut, data, focus, attribution, nearby)

    row = %{
      "root_id" => event["root_id"],
      "event_id" => event["event_id"],
      "span_id" => event["span_id"],
      "terminal_id" => focus.stop["event_id"],
      "missing_start" => is_nil(focus.start),
      "at" => event["at"],
      "kind" => event["kind"],
      "module" => event["attrs"]["component"] || event["attrs"]["view"],
      "event" => event["attrs"]["event"],
      "connected" => event["attrs"]["connected"],
      "outcome" => focus.stop["phase"] || "open",
      "duration_us" => focus.stop["duration_us"],
      "statements" => statements,
      "finding_ids" => Enum.map(findings, & &1["id"])
    }

    key = {rank(List.first(findings)), String.to_integer(event["seq"]), event["event_id"]}
    {key, row, assigned, issues}
  end

  defp analyze(_, _, %{start: nil}, _, _), do: {[], nil, 0, []}

  defp analyze(cut, data, focus, attribution, nearby) do
    extra = if nearby, do: [%{nearby | stage: "adjacent"}], else: []

    owners =
      attribution.owners
      |> Enum.sort_by(&(&1.span != focus))
      |> Kernel.++(extra)
      |> Database.group(data.keys)

    coverage = Facts.coverage(cut, data, attribution, focus)
    findings = Findings.evaluate(cut, owners, coverage.db != [])
    sync = Enum.filter(owners, &(&1.stage == "sync"))
    statements = Enum.sum_by(sync, & &1.db["statements"])

    issues =
      for {true, issue} <- [
            {attribution.ambiguous or attribution.discontinuity, :ambiguous_attribution},
            {Enum.any?(owners, & &1.overflow), :group_limit},
            {Enum.any?(owners, &(&1.unknown or &1.samples != &1.population)), :equality_denied}
          ],
          do: issue

    {findings, statements, Enum.sum_by(attribution.owners, &length(&1.queries)), issues}
  end

  defp rank(nil), do: {"none", 0, 0}

  defp rank(row) do
    impact = row["duration_us"] || row["queue_us_sum"] || row["query_us_sum"] || -1
    {row["confidence"], -impact, -(row["count"] || 1)}
  end
end
