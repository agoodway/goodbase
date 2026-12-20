defmodule GoodBase.Runtime.Diagnostics.Enrichment do
  @moduledoc """
  Local report reduction over the reader's already authorized, bounded scan.
  Keep the revision pinned through this call and apply presentation limits
  afterwards. Equality and path permissions default to denied. A source index
  must correspond to the entries prepared before capture.
  """

  alias GoodBase.Runtime.Diagnostics.Enrichment.Sources
  alias GoodBase.Runtime.Diagnostics.Reducer
  alias GoodBase.Runtime.Diagnostics.Render.Relation
  alias GoodBase.Runtime.Observation.{Cut, Emitter, Event, Revision}
  alias GoodBase.Runtime.SourceIndex

  @type option :: Reducer.option() | {:paths, boolean()} | {:source_index, SourceIndex.t()}

  @doc "Reduces once, rekeys every public group and verifies optional navigation hints."
  @spec reduce(Revision.t(), [Event.t()], binary(), [option()]) :: Reducer.result()
  def reduce(revision, rows, start_id, opts \\ []) do
    capture = Emitter.enrichment(revision.cut.epoch, opts)
    allowed = is_function(capture.fingerprint, 2)
    policy = [equality: allowed, scan_limit: opts[:scan_limit] === true]

    with {:ok, report} <- Reducer.reduce(revision, rows, start_id, policy) do
      index = retained(revision, rows)
      report = validate_adjacency(report, revision, index)
      queries = queries(report["owners"], index)
      locations = locations(report, queries, capture.sources, opts[:source_index])
      queries = Enum.map(queries, &localize_row(&1, locations))
      {groups, gaps} = groups(report, revision.cut, index, capture.fingerprint, locations)
      gaps = Enum.uniq(gaps ++ for(row <- queries, gap = row["source_gap"], do: gap))
      owners = Enum.map(report["owners"], &owner(&1, groups, locations))

      {:ok,
       %{
         report
         | "coverage" => Map.put(report["coverage"], "location_gaps", gaps),
           "focus" => Map.put(localize(report["focus"], locations), "queries", queries),
           "owners" => owners,
           "renders" => Enum.filter(owners, &(&1["kind"] == "lv.render")),
           "findings" => Enum.map(report["findings"], &finding(&1, groups))
       }}
    end
  end

  defp retained(revision, rows) do
    lower = if revision.missing, do: elem(revision.missing, 1), else: 0

    for row <- rows,
        {:ok, event} <- [Cut.project(revision.cut, row)],
        String.to_integer(event["seq"]) > lower,
        into: %{},
        do: {event["event_id"], row}
  end

  defp queries(owners, index) do
    for %{"stage" => "sync", "query_ids" => ids} <- owners, id <- ids do
      event = Map.fetch!(index, id).payload
      attrs = event["attrs"]

      %{
        "event_id" => id,
        "repo" => attrs["repo"],
        "operation" => attrs["operation"],
        "query_us" => attrs["query_us"],
        "queue_us" => attrs["queue_us"],
        "result" => attrs["result"]
      }
    end
    |> Enum.sort_by(&(&1["query_us"] || -1), :desc)
  end

  defp locations(report, queries, sources, %SourceIndex{} = index) when not is_nil(sources) do
    ids =
      [report["focus"]["event_id"]] ++
        Enum.map(queries, & &1["event_id"]) ++
        Enum.map(report["owners"], & &1["event_id"]) ++
        Enum.flat_map(report["owners"], & &1["query_ids"])

    Sources.resolve(sources, index, Enum.uniq(ids))
  end

  defp locations(_, _, _, _), do: %{}

  defp localize(%{"kind" => kind} = row, locations)
       when kind in ~w(lv.event lv.component_event lv.render), do: localize_row(row, locations)

  defp localize(row, _), do: row

  defp localize_row(row, locations) do
    case Map.get(locations, row["event_id"], "source_unavailable") do
      source when is_map(source) -> Map.put(row, "source", source)
      gap -> Map.put(row, "source_gap", gap)
    end
  end

  defp groups(report, cut, index, fingerprint, locations) do
    for owner <- report["owners"],
        owner["groups"] != [],
        members = members(owner, index),
        group <- owner["groups"],
        reduce: {%{}, []} do
      {groups, gaps} ->
        row = Map.fetch!(index, hd(group["evidence"]))
        ids = Map.fetch!(members, member_key(row))
        label = fingerprint.(cut, row)
        sites = Map.put(sites(ids, locations), "fingerprint", label)

        missing =
          for id <- ids,
              gap = Map.get(locations, id, "source_unavailable"),
              is_binary(gap),
              do: gap

        {Map.put(groups, group["fingerprint"], sites), Enum.uniq(gaps ++ missing)}
    end
  end

  defp members(owner, index) do
    owner["query_ids"]
    |> Enum.filter(fn id ->
      event = Map.fetch!(index, id).payload

      event["attrs"]["operation"] == "SELECT" and event["attrs"]["result"] == "ok" and
        "equality_unavailable" not in Map.get(event, "flags", [])
    end)
    |> Enum.group_by(&member_key(Map.fetch!(index, &1)))
  end

  defp member_key(row), do: {row.payload["attrs"]["repo"], row.equality}

  defp sites(ids, locations) do
    found = for id <- ids, site = locations[id], is_map(site), do: site
    counts = found |> Enum.frequencies() |> Enum.sort_by(fn {site, n} -> {-n, site} end)

    %{
      "sites" => for({site, n} <- Enum.take(counts, 3), do: Map.put(site, "count", n)),
      "missing_sites" => length(ids) - length(found),
      "omitted_sites" => max(length(counts) - 3, 0)
    }
  end

  defp owner(row, groups, locations) do
    row |> localize(locations) |> replace_groups(groups)
  end

  defp replace_groups(%{"groups" => rows} = row, groups) do
    Map.put(row, "groups", Enum.map(rows, &replace_group(&1, groups)))
  end

  defp replace_groups(row, _), do: row

  defp replace_group(row, groups), do: Map.merge(row, Map.fetch!(groups, row["fingerprint"]))

  defp finding(%{"code" => "db.repeat"} = row, groups) do
    row |> replace_group(groups) |> Map.put("hypothesis", "possible_loop")
  end

  defp finding(row, groups), do: replace_groups(row, groups)

  defp validate_adjacency(report, revision, index) do
    case Enum.find(report["renders"], &(&1["relation"] == "adjacent")) do
      nil ->
        report

      render ->
        callback = endpoints(report["focus"], index)
        candidate = endpoints(render, index)

        case Relation.classify(revision, callback, [candidate]) do
          {:adjacent, :low} -> report
          _ -> discard_adjacent(report, render["span_id"])
        end
    end
  end

  defp endpoints(row, index), do: {index[row["event_id"]], index[row["terminal_id"]]}

  defp discard_adjacent(report, span) do
    owners = Enum.reject(report["owners"], &(&1["span_id"] == span))
    findings = Enum.reject(report["findings"], &(&1["owner"] == span))
    counts = Enum.frequencies_by(findings, & &1["code"])

    totals =
      Map.new(report["finding_counts"], fn {code, entry} ->
        {code, Map.put(entry, "count", Map.get(counts, code, 0))}
      end)

    %{
      report
      | "owners" => owners,
        "findings" => findings,
        "finding_counts" => totals,
        "suppressed" => Enum.count(findings, &Map.has_key?(&1, "suppressed")),
        "render_status" =>
          if(Enum.any?(owners, &(&1["kind"] == "lv.render")), do: "observed", else: "unknown")
    }
  end
end
