defmodule GoodBase.Runtime.Diagnostics.Reducer.Evidence do
  @moduledoc false

  alias GoodBase.Runtime.Observation.Cut

  @max_bytes 8 * 1024 * 1024
  @max_records 10_000
  @max_spans 2_000
  @identity ~w(emitter_id kind span_id root_id parent_span_id evidence view_id run_id)

  @doc "Indexes retained events and spans for one revision, reporting scan gaps and rejecting rows from another epoch."
  def read(revision, rows, opts) do
    cut = revision.cut

    equality =
      opts[:equality] === true and :equality in cut.coverage.enabled and
        :equality not in cut.coverage.disabled and
        not Enum.any?(
          cut.coverage.gaps,
          &(&1.family in [:all, :equality] and &1.reason == :source_disabled)
        )

    if Enum.any?(rows, &(&1.epoch != cut.epoch)) do
      {:error, :recorder_restarted}
    else
      project(revision, rows, equality, opts)
    end
  end

  defp project(%{cut: cut} = revision, rows, equality, opts) do
    projected =
      for row <- rows,
          {:ok, event} <- [Cut.project(cut, row)],
          seq = String.to_integer(event["seq"]),
          retained?(seq, revision.missing),
          do: {seq, event, if(equality, do: row.equality), row.bytes}

    index(projected, revision, equality, opts)
  end

  defp index(projected, revision, equality, opts) do
    {records, capped} = projected |> Enum.sort() |> Enum.dedup() |> bounded()
    groups = Enum.group_by(records, fn {_, e, _, _} -> e["event_id"] end)
    unique = for {_, [{_, event, _, _}]} <- groups, do: event
    keys = for {id, [{_, _, <<_::256>> = key, _}]} <- groups, into: %{}, do: {id, key}
    events = Enum.sort_by(unique, &order/1)
    {spans, overflow, broken} = pair(events)

    issues = [
      scan_limit: capped or opts[:scan_limit] === true or overflow,
      ambiguous_attribution: length(unique) != map_size(groups) or broken,
      evicted: revision.missing != nil
    ]

    {:ok,
     %{
       events: events,
       spans: spans,
       keys: keys,
       equality: equality,
       issues: for({issue, true} <- issues, do: issue)
     }}
  end

  defp retained?(_, nil), do: true
  defp retained?(seq, {_, last}), do: seq > last

  defp bounded(records) do
    {kept, _, _} =
      Enum.reduce_while(records, {[], 0, 0}, fn {_, _, _, bytes} = row, {acc, n, size} ->
        if n < @max_records and size + bytes <= @max_bytes,
          do: {:cont, {[row | acc], n + 1, size + bytes}},
          else: {:halt, {acc, n, size}}
      end)

    {kept, length(kept) < length(records)}
  end

  @doc "Returns a sort key by emitter and numeric emitter sequence, breaking ties by event ID."
  def order(e), do: {e["emitter_id"], String.to_integer(e["emitter_seq"]), e["event_id"]}

  defp pair(events) do
    endpoints = Enum.reject(events, &(&1["phase"] == "point"))

    groups =
      endpoints
      |> Enum.group_by(& &1["span_id"])
      |> Enum.sort_by(fn {_, es} ->
        Enum.min(Enum.map(es, &String.to_integer(&1["seq"])))
      end)

    indexed = Enum.take(groups, @max_spans)
    spans = for {id, es} <- indexed, span = span(es), into: %{}, do: {id, span}
    {spans, length(groups) > @max_spans, map_size(spans) != length(indexed)}
  end

  defp span([%{"phase" => "start"} = start]), do: %{start: start, stop: nil}
  defp span([stop]), do: %{start: nil, stop: stop}

  defp span([%{"phase" => "start"} = start, %{"phase" => phase} = stop]) when phase != "start" do
    if Map.take(start, @identity) == Map.take(stop, @identity) and
         start["emitter_seq"] != stop["emitter_seq"] and start["mono_us"] <= stop["mono_us"],
       do: %{start: start, stop: stop}
  end

  defp span(_), do: nil

  @doc "Looks up a root by start event ID and returns `{:error, :scan_limit}` on a miss if the scan was capped."
  def select(data, cut, id) do
    case Enum.find(data.spans, fn {_, span} -> span.start["event_id"] == id end) do
      {_, span} ->
        check_claim(cut, span)

      nil ->
        if :scan_limit in data.issues, do: {:error, :scan_limit}, else: {:error, :unknown_focus}
    end
  end

  defp check_claim(%{match: :window}, %{start: %{"evidence" => "root"}} = span), do: {:ok, span}
  defp check_claim(%{match: :window}, _), do: {:error, :unknown_focus}

  defp check_claim(%{match: claim, selector: selector}, %{start: start} = span) do
    if start["event_id"] == claim.root_event_id and start["evidence"] == "root" and
         start["kind"] == "lv.event" and start["mono_us"] == claim.start_us and
         start["view_id"] == selector.view_id and start["attrs"]["connected"] == true and
         start["attrs"]["view"] == selector.view and start["attrs"]["event"] == selector.event,
       do: {:ok, span},
       else: {:error, :unknown_focus}
  end

  @doc "Returns the next matching render within 10 ms as a hint for a fully covered window, or `nil`."
  def adjacent(%{match: :window, coverage: %{state: :covered}}, %{issues: []} = data, %{
        stop: %{"phase" => "stop", "kind" => kind} = stop
      })
      when kind in ["lv.event", "lv.component_event"] do
    seq = String.to_integer(stop["emitter_seq"]) + 1

    candidates =
      Enum.filter(data.events, fn e ->
        e["emitter_id"] == stop["emitter_id"] and String.to_integer(e["emitter_seq"]) == seq
      end)

    with [%{"kind" => "lv.render", "phase" => "start", "evidence" => "root"} = render] <-
           candidates,
         true <- render["root_id"] != stop["root_id"],
         true <- (render["mono_us"] - stop["mono_us"]) in 0..10_000,
         true <- target(render) != nil and target(render) == target(stop),
         %{start: ^render} = span <- data.spans[render["span_id"]] do
      span
    else
      _ -> nil
    end
  end

  def adjacent(_, _, _), do: nil

  @doc "Returns the connected view ID, view and component as a tuple, or `nil` for an unknown target."
  def target(%{"view_id" => id, "attrs" => %{"connected" => true, "view" => view} = attrs} = e)
      when view != "other" do
    if attrs["component"] != "other" and
         (e["kind"] != "lv.component_event" or attrs["component"] != nil),
       do: {id, view, attrs["component"]}
  end

  def target(_), do: nil
end
