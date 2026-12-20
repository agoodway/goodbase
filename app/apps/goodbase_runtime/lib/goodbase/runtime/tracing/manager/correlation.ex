defmodule GoodBase.Runtime.Tracing.Manager.Correlation do
  @moduledoc false

  alias GoodBase.Runtime.Observation
  alias GoodBase.Runtime.Observation.Reader

  # Admission resolves the monitored, process-local view incarnation to the
  # trace target. Process-only traces and windows lack this claimed root proof.
  @doc "Resolves a complete view trace to its sealed callback interval when the revision is stable."
  def interval(ctx, %{"view_id" => view, "coverage" => "complete_in_scope"} = trace)
      when is_binary(view) do
    with {:ok, cut} <- Observation.context(ctx),
         {:ok, snapshot} <- Reader.read(cut, trace["observation_id"], nil, 1000),
         {_, _, _} = interval <- match_interval(snapshot, trace),
         :ok <- Reader.check(cut, snapshot.revision) do
      interval
    else
      _ -> nil
    end
  end

  def interval(_, _), do: nil

  @doc "Matches a single connected callback to the trace and returns its time bounds and span ID."
  def match_interval(
        %{
          scan_limit: false,
          revision: %{
            missing: nil,
            cut: %{
              state: :sealed,
              runtime_id: runtime,
              epoch: epoch,
              observation_id: id,
              coverage: %{state: :covered, trace: :active},
              selector: %{view_id: view, view: module, event: event},
              match: %{root_id: root, root_event_id: first, start_us: from}
            }
          },
          rows: rows
        },
        %{"runtime_id" => runtime, "epoch" => epoch, "observation_id" => id, "view_id" => view}
      ) do
    callbacks =
      for %{payload: row} <- rows,
          row["kind"] in ~w(lv.event lv.component_event lv.mount lv.params lv.render lv.component_update),
          do: row

    with [start, stop] <- callbacks,
         %{"event_id" => ^first, "mono_us" => ^from, "phase" => "start"} <- start,
         %{"phase" => phase, "mono_us" => last} when phase in ["stop", "exception"] <- stop,
         true <- from < last and same_callback?(start, stop),
         %{
           "kind" => "lv.event",
           "evidence" => "root",
           "root_id" => ^root,
           "view_id" => ^view,
           "span_id" => span,
           "attrs" => %{"connected" => true, "view" => ^module, "event" => ^event}
         } <- start do
      {from, last, span}
    else
      _ -> nil
    end
  end

  def match_interval(_, _), do: nil

  defp same_callback?(start, stop) do
    fields = ~w(kind evidence root_id view_id span_id emitter_id attrs)

    Map.take(start, fields) == Map.take(stop, fields) and
      String.to_integer(start["emitter_seq"]) < String.to_integer(stop["emitter_seq"])
  end

  # Native timestamps were truncated to microseconds on both paths.
  @doc "Returns the span ID only for timestamps strictly inside the callback interval."
  def overlap({from, until, span}, at) when from < at and at < until, do: span
  def overlap(_, _), do: nil
end
