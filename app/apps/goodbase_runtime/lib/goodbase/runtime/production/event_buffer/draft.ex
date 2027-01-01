defmodule GoodBase.Runtime.Production.EventBuffer.Draft do
  @moduledoc """
  Closed collector projection for the bounded ingress slots. Only IDs, an
  operator alias, fixed query categories and numeric timings cross the slot.
  The writer formats the source timestamp and mints unreferenced IDs before
  running Event validation and exact byte accounting.
  """

  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Observation.{Event, Repo}
  alias GoodBase.Runtime.Production.EventBuffer.Projection
  alias GoodBase.Runtime.Production.Fields

  @max 9_223_372_036_854_775_807
  @derive {Inspect, only: [:bytes]}
  @enforce_keys [:payload, :anchor, :bytes, :root, :emitter, :seq, :span, :elapsed]
  defstruct @enforce_keys

  @doc "Project at the source after binding and rate checks, never enqueue the frame or metadata."
  def project(handle, root, frame, anchor, input) do
    with %{root: ^root, span: span, emitter: emitter, seq: seq} when seq in 1..@max <- frame,
         true <- Fields.id?(span, "sp_") and Fields.id?(emitter, "em_"),
         true <- is_integer(anchor) and anchor in 0..@max,
         {fields, source, bound} <- fields(input, handle),
         elapsed when elapsed in 0..@max <- Context.now(handle) do
      draft = %__MODULE__{
        payload: fields,
        anchor: anchor,
        bytes: bound,
        elapsed: elapsed,
        root: :binary.copy(root),
        span: :binary.copy(span),
        emitter: :binary.copy(emitter),
        seq: seq
      }

      reserve(draft, handle, source)
    else
      _ -> {:error, :projection}
    end
  catch
    _, _ -> {:error, :projection}
  end

  # Smaller operator limits need exact accounting before admission.
  defp reserve(draft, handle, source) when draft.bytes <= handle.limits.event_bytes,
    do: {:ok, draft, source}

  defp reserve(draft, handle, source) do
    with {:ok, row} <- materialize(draft, handle), do: {:ok, row, source}
  end

  # With 19-digit timings and sequences, both flags and all four query
  # components the reserved JSON is at most 698 bytes. No SQL leaves Repo.
  defp fields({:query, measurements, metadata}, _) do
    {:ok, attrs, duration, flags, :disabled} = Repo.project(measurements, metadata)

    payload = %{
      "kind" => "db.query",
      "attrs" => attrs,
      "event_id" => make_ref(),
      "flags" => flags
    }

    {duration(payload, duration), nil, 768}
  end

  # A 96-byte ASCII action and the longest kind and phase reserve at most 562 bytes.
  defp fields({{source, target, event}, phase, us, id}, handle)
       when source in [:live_view, :live_component] and phase in [:start, :stop, :exception] do
    kind = if source == :live_view, do: "lv.event", else: "lv.component_event"
    action = Projection.action(handle, {target, event})

    payload = %{
      "kind" => kind,
      "phase" => phase_name(phase),
      "action" => :binary.copy(action),
      "event_id" => event_id(id)
    }

    {duration(payload, us), {kind, target, event}, 600}
  end

  defp phase_name(:start), do: "start"
  defp phase_name(:stop), do: "stop"
  defp phase_name(:exception), do: "exception"

  defp event_id(nil), do: make_ref()

  defp event_id(id) do
    true = Fields.id?(id, "ev_")
    :binary.copy(id)
  end

  defp duration(payload, nil), do: payload
  defp duration(payload, us) when us in 0..@max, do: Map.put(payload, "duration_us", us)

  @doc "Expand a sanitized draft or pass through an already validated event."
  def materialize(%Event{} = row, _), do: {:ok, row}

  def materialize(%__MODULE__{payload: payload} = draft, handle) do
    at = DateTime.from_unix!(draft.anchor + draft.elapsed, :microsecond)
    id = payload["event_id"]

    payload =
      Map.merge(payload, %{
        "at" => DateTime.to_iso8601(at),
        "event_id" => if(is_reference(id), do: Context.id("ev_"), else: id),
        "root_id" => draft.root,
        "emitter_id" => draft.emitter,
        "emitter_seq" => Integer.to_string(draft.seq),
        "mono_us" => draft.elapsed
      })

    case payload do
      %{"kind" => "db.query", "attrs" => attrs} ->
        row =
          Map.merge(payload, %{
            "span_id" => Context.id("sp_"),
            "parent_span_id" => draft.span,
            "phase" => "point",
            "evidence" => "scoped",
            "attrs" => Map.delete(attrs, "repo")
          })

        Event.stage(handle.epoch, row, %{})

      %{"kind" => kind, "action" => action} ->
        row =
          Map.merge(Map.delete(payload, "action"), %{
            "span_id" => draft.span,
            "evidence" => "root",
            "attrs" => %{"connected" => true, "event" => action}
          })

        Event.stage(handle.epoch, row, %{{kind, "event", nil} => MapSet.new([action])})
    end
  catch
    _, _ -> {:error, :projection}
  end
end
