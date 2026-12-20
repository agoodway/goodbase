defmodule GoodBase.Runtime.Diagnostics.Render.Relation do
  @moduledoc """
  Report-only classification of paired recorder spans. A direct scoped edge
  proves enclosure. Adjacency is a low-confidence hint and confers neither
  parentage nor membership in any callback total.
  """

  alias GoodBase.Runtime.Observation.{Cut, Event, Revision}

  @type span :: {Event.t(), Event.t()}
  @type result :: {:proven, :high} | {:adjacent, :low} | :none_observed | :unknown
  @identity ~w(kind span_id emitter_id evidence root_id parent_span_id view_id)

  @doc """
  REDUCE supplies a single authorized revision and deduplicated endpoint pairs.
  Pass the direct render under consideration, or the candidate list for the
  callback's window when there is no explicit edge. Pass :unknown for a capped
  scan, conflicting evidence or unmatched endpoints. [] means a complete search
  found no render in scope. Component module equality cannot identify an
  instance, so component callbacks need an explicit edge in v1.
  """
  @spec classify(Revision.t(), span(), [span()] | :unknown) :: result()
  def classify(%Revision{cut: %Cut{state: :sealed} = cut} = revision, callback, candidates) do
    with {:ok, start, stop} <- endpoints(cut, callback),
         true <- start["kind"] in ["lv.event", "lv.component_event"],
         true <- start["evidence"] == "root" do
      classify_candidates(revision, start, stop, candidates)
    else
      _ -> :unknown
    end
  end

  def classify(_, _, _), do: :unknown

  defp classify_candidates(revision, _, _, []) do
    if covered?(revision), do: :none_observed, else: :unknown
  end

  defp classify_candidates(revision, start, stop, [candidate]) do
    with {:ok, render, terminal} <- endpoints(revision.cut, candidate),
         true <- render["kind"] == "lv.render",
         true <- render["span_id"] != start["span_id"],
         true <- render["emitter_id"] == start["emitter_id"],
         true <- render["view_id"] == start["view_id"] do
      cond do
        enclosed?(start, stop, render, terminal) -> {:proven, :high}
        adjacent?(revision, stop, render) -> {:adjacent, :low}
        true -> :unknown
      end
    else
      _ -> :unknown
    end
  end

  defp classify_candidates(_, _, _, _), do: :unknown

  defp endpoints(cut, {%Event{} = first, %Event{} = last}) do
    with {:ok, start} <- Cut.project(cut, first),
         {:ok, stop} <- Cut.project(cut, last),
         true <- start["phase"] == "start" and stop["phase"] in ["stop", "exception"],
         true <- start["event_id"] != stop["event_id"] and ordered?(start, stop),
         true <- Map.take(start, @identity) == Map.take(stop, @identity),
         true <- target(start) == target(stop),
         false <- lost?(start) or lost?(stop) do
      {:ok, start, stop}
    else
      _ -> :unknown
    end
  end

  defp endpoints(_, _), do: :unknown

  defp target(event), do: Map.take(event["attrs"], ~w(connected view component))
  defp lost?(event), do: "context_lost" in Map.get(event, "flags", [])
  defp sequence(event), do: String.to_integer(event["emitter_seq"])

  defp ordered?(a, b), do: sequence(a) < sequence(b) and a["mono_us"] <= b["mono_us"]

  defp enclosed?(start, stop, render, terminal) do
    render["evidence"] == "scoped" and render["parent_span_id"] == start["span_id"] and
      render["root_id"] == start["root_id"] and ordered?(start, render) and
      ordered?(terminal, stop)
  end

  defp adjacent?(%Revision{cut: %Cut{selector: :window, match: :window}} = revision, stop, render) do
    covered?(revision) and stop["phase"] == "stop" and stop["kind"] == "lv.event" and
      render["evidence"] == "root" and render["root_id"] != stop["root_id"] and
      sequence(render) == sequence(stop) + 1 and
      (render["mono_us"] - stop["mono_us"]) in 0..10_000 and
      same_view?(stop, render)
  end

  defp adjacent?(_, _, _), do: false

  defp same_view?(stop, render) do
    case target(stop) do
      %{"connected" => true, "view" => view} = attrs
      when view != "other" and not is_map_key(attrs, "component") ->
        is_binary(stop["view_id"]) and target(render) == attrs

      _ ->
        false
    end
  end

  defp covered?(%Revision{
         missing: nil,
         cut: %{coverage: %{state: :covered, gaps: [], enabled: enabled}}
       }),
       do: :lv in enabled and :render in enabled

  defp covered?(_), do: false
end
