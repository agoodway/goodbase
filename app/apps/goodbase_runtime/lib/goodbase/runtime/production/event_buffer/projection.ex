defmodule GoodBase.Runtime.Production.EventBuffer.Projection do
  @moduledoc """
  Counts-only prod-v1 projection. Input is an unstamped EMIT projection, or
  a lazy producer of one. Rebuild even Event structs before entering ingress.
  Only exact operator mappings from {view or component, event} supply aliases.
  """

  alias GoodBase.Runtime.Observation.Event
  alias GoodBase.Runtime.Production.Fields

  @fields ~w(event_id span_id root_id parent_span_id emitter_id emitter_seq kind phase at mono_us evidence duration_us flags)
  @db ~w(operation result queue_us query_us decode_us idle_us)
  @callbacks ~w(lv.event lv.component_event)

  @doc "Check operator-defined mappings from view and event pairs to public action names."
  def aliases?(aliases) when is_map(aliases) do
    Enum.all?(aliases, fn
      {{view, event}, action} ->
        Enum.all?([view, event, action], &(Fields.label?(&1) and &1 != "other"))

      _ ->
        false
    end)
  end

  def aliases?(_), do: false

  @doc "Rebuild a bound callback or query with only the fields allowed in production history."
  def project(handle, root, producer) do
    with {:ok, payload} <- unpack(producer.(), handle.epoch),
         %{"root_id" => ^root, "attrs" => attrs} when is_map(attrs) <- payload,
         {attrs, labels} <- attributes(payload, handle.aliases) do
      clean = Map.put(Map.take(payload, @fields), "attrs", attrs)
      Event.stage(handle.epoch, clean, labels)
    else
      _ -> {:error, :projection}
    end
  catch
    _, _ -> {:error, :projection}
  end

  defp unpack(%Event{visibility: :public, epoch: epoch, payload: payload}, epoch),
    do: unpack(payload, epoch)

  defp unpack(data, _) when is_map(data) and not is_struct(data) and not is_map_key(data, "seq"),
    do: {:ok, data}

  defp unpack(_, _), do: :error

  defp attributes(
         %{"kind" => kind, "evidence" => "root", "attrs" => %{"connected" => true} = attrs},
         aliases
       )
       when kind in @callbacks do
    module = if kind == "lv.component_event", do: attrs["component"], else: attrs["view"]
    action = Map.get(aliases, {module, attrs["event"]}, "other")
    {%{"connected" => true, "event" => action}, %{{kind, "event", nil} => MapSet.new([action])}}
  end

  defp attributes(%{"kind" => "db.query", "evidence" => "scoped", "attrs" => attrs}, _) do
    {Map.take(attrs, @db), %{}}
  end

  defp attributes(_, _), do: :error
end
