defmodule GoodBase.Runtime.Diagnostics.Reducer.Ownership do
  @moduledoc false

  alias GoodBase.Runtime.Diagnostics.Reducer.Evidence

  @max_depth 32

  @doc "Assigns each query under the selected root to one verified parent span and lists unresolved queries separately."
  def assign(data, focus) do
    root = focus.start["root_id"]
    context = index(data, root)
    selected = focus.start["span_id"]

    paths =
      for {id, %{start: start}} when start != nil <- context.spans,
          path = ancestors(start, context, selected, []),
          into: %{},
          do: {id, path}

    queries = Enum.filter(context.events, &(&1["kind"] == "db.query"))
    buckets = Enum.group_by(queries, &owner(&1, paths, context))

    owners =
      for {id, path} <- paths do
        span = context.spans[id]

        %{
          span: span,
          id: id,
          stage: stage(tl(path)),
          queries: Map.get(buckets, id, []),
          top_render: top_render?(path),
          path: Enum.map(path, & &1["span_id"])
        }
      end

    unassigned = Map.get(buckets, nil, [])
    orphaned = Enum.reject(context.spans, fn {id, _} -> Map.has_key?(paths, id) end)
    owners = Enum.sort_by(owners, &Evidence.order(&1.span.start))

    %{
      owners: owners,
      discontinuity: discontinuity?(context.events),
      orphaned: Enum.sort(orphaned),
      unassigned: unassigned,
      ambiguous: context.conflict or unassigned != [] or orphaned != []
    }
  end

  defp discontinuity?(events) do
    events
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.any?(fn [a, b] ->
      a["emitter_id"] == b["emitter_id"] and
        String.to_integer(a["emitter_seq"]) + 1 != String.to_integer(b["emitter_seq"])
    end)
  end

  defp index(data, root) do
    events = Enum.filter(data.events, &(&1["root_id"] == root))

    spans =
      Map.filter(data.spans, fn {_, span} -> (span.start || span.stop)["root_id"] == root end)

    enqueues =
      for %{"kind" => "job.enqueue", "attrs" => %{"result" => "ok"}} = e <- events,
          into: %{},
          do: {e["span_id"], e}

    {parents, conflict} = stack(events)
    %{events: events, spans: spans, enqueues: enqueues, parents: parents, conflict: conflict}
  end

  defp stack(events) do
    {_, parents, conflict} =
      Enum.reduce(events, {%{}, %{}, false}, fn event, {stacks, parents, bad} ->
        emitter = event["emitter_id"]
        stack = Map.get(stacks, emitter, [])
        {rest, valid} = advance(event, stack)

        parents =
          if valid,
            do: Map.put(parents, event["event_id"], event["parent_span_id"]),
            else: parents

        {Map.put(stacks, emitter, rest), parents, bad or not valid}
      end)

    {parents, conflict}
  end

  defp advance(%{"phase" => phase, "span_id" => id}, [id | rest])
       when phase in ~w(stop exception),
       do: {rest, true}

  defp advance(%{"phase" => phase}, stack) when phase in ~w(stop exception), do: {stack, false}

  defp advance(e, stack) do
    valid =
      if e["evidence"] == "scoped",
        do: List.first(stack) == e["parent_span_id"],
        else: stack == []

    next = if e["phase"] == "start", do: [e["span_id"] | stack], else: stack
    {next, valid and "context_lost" not in Map.get(e, "flags", [])}
  end

  defp ancestors(_, _, _, path) when length(path) > @max_depth, do: nil
  defp ancestors(%{"span_id" => selected} = event, _, selected, path), do: [event | path]

  defp ancestors(event, context, selected, path) do
    with parent when not is_nil(parent) <- parent(event, context) do
      ancestors(parent, context, selected, [event | path])
    end
  end

  defp parent(%{"evidence" => "enqueue_run", "run_id" => run} = event, context) do
    case context.enqueues[event["parent_span_id"]] do
      %{"run_id" => ^run} = enqueue -> enqueue
      _ -> nil
    end
  end

  defp parent(%{"evidence" => "propagated"} = event, context) do
    context.spans[event["parent_span_id"]][:start]
  end

  defp parent(%{"evidence" => "scoped"} = e, context) do
    id = context.parents[e["event_id"]]

    case context.spans[id] do
      %{start: start, stop: stop} when start != nil ->
        if inside?(e, start, stop), do: start

      _ ->
        nil
    end
  end

  defp parent(_, _), do: nil

  defp inside?(e, start, stop) do
    seq = String.to_integer(e["emitter_seq"])

    seq > String.to_integer(start["emitter_seq"]) and e["mono_us"] >= start["mono_us"] and
      (is_nil(stop) or
         (seq < String.to_integer(stop["emitter_seq"]) and e["mono_us"] <= stop["mono_us"]))
  end

  defp owner(query, paths, context) do
    id = query["parent_span_id"]
    if Map.has_key?(paths, id) and parent(query, context) != nil, do: id
  end

  defp stage(path) do
    cond do
      Enum.any?(path, &(&1["kind"] in ["job.perform", "async.work"])) -> "async"
      Enum.any?(path, &(&1["kind"] == "lv.render")) -> "render"
      true -> "sync"
    end
  end

  defp top_render?(path) do
    List.last(path)["kind"] == "lv.render" and Enum.count(path, &(&1["kind"] == "lv.render")) == 1
  end
end
