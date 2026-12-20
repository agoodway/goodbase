defmodule GoodBase.Runtime.Diagnostics.Report.Terminal do
  @moduledoc false

  alias GoodBase.Runtime.Diagnostics.Reducer.{Database, Evidence, Findings}
  alias GoodBase.Runtime.Verification.MetricRegistry

  @doc "Describe a surviving terminal event without inferring duration budgets or query ownership."
  def build(snapshot, id, opts) do
    with {:ok, data} <- Evidence.read(snapshot.revision, snapshot.rows, opts) do
      select(data, candidates(data, id))
    end
  end

  defp select(data, [stop]) do
    queries =
      for e <- data.events, e["root_id"] == stop["root_id"], e["kind"] == "db.query", do: e

    {:ok, report(stop, queries), length(queries), data.issues}
  end

  defp select(data, _) do
    if :scan_limit in data.issues, do: {:error, :scan_limit}, else: {:error, :unknown_focus}
  end

  defp candidates(data, id) do
    for {_, %{start: nil, stop: stop}} <- data.spans,
        stop["evidence"] == "root",
        id in [stop["event_id"], stop["root_id"]],
        do: stop
  end

  defp report(stop, queries) do
    codes = Map.keys(Findings.counts([], []))

    %{
      "root_event_id" => nil,
      "root_id" => stop["root_id"],
      "focus" => focus(stop),
      "metrics" => metrics(),
      "unattributed" => Database.summarize(queries),
      "owners" => [],
      "orphaned" => [],
      "repos" => [],
      "renders" => [],
      "render_status" => "unknown",
      "findings" => [],
      "finding_counts" => Findings.counts([], codes),
      "suppressed" => 0
    }
  end

  defp focus(stop) do
    stop
    |> Map.take(~w(event_id root_id span_id kind at late emitter_id seq))
    |> Map.merge(%{
      "module" => stop["attrs"]["component"] || stop["attrs"]["view"],
      "event" => stop["attrs"]["event"],
      "connected" => stop["attrs"]["connected"],
      "missing_start" => true,
      "outcome" => stop["phase"],
      "terminal_id" => stop["event_id"],
      "ended_at" => stop["at"],
      "flags" => Map.get(stop, "flags", []),
      "view_id" => stop["view_id"],
      "duration_us" => stop["duration_us"],
      "db" => nil,
      "by_repo" => []
    })
  end

  defp metrics do
    for name <- MetricRegistry.names(),
        {:ok, %{source: :diagnostics} = definition} <- [MetricRegistry.fetch(name)],
        into: %{} do
      {name,
       %{
         "unit" => definition.unit,
         "semantics" => definition.semantics,
         "population" => nil,
         "samples" => 0,
         "value" => nil,
         "gaps" => [%{"code" => "missing_start", "lost" => nil}],
         "refs" => [],
         "omitted_refs" => 0
       }}
    end
  end
end
