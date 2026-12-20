defmodule GoodBase.Runtime.History.Page do
  @moduledoc "Closed request and record schemas shared by the history readers."
  alias GoodBase.Runtime.Contract.Fields

  @sources ~w(logger debug telemetry)
  @levels ~w(debug info notice warning error critical alert emergency)
  @gaps ~w(dropped overwritten evicted clock_regression before_missing after_missing byte_limit unavailable)
  @telemetry %{
    "phoenix.router_dispatch.exception" => ~w(duration_us),
    "phoenix.live_view.mount.exception" => ~w(duration_us),
    "phoenix.live_view.handle_params.exception" => ~w(duration_us),
    "phoenix.live_view.handle_event.exception" => ~w(duration_us),
    "phoenix.live_component.handle_event.exception" => ~w(duration_us),
    "goodbase.jobs.perform.exception" => ~w(duration_us),
    "pgflow.worker.task.exception" => ~w(duration_us),
    "phoenix.router_dispatch.stop" => ~w(duration_us route status),
    "phoenix.live_view.mount.stop" => ~w(duration_us),
    "phoenix.live_view.handle_params.stop" => ~w(duration_us),
    "phoenix.live_view.handle_event.stop" => ~w(duration_us),
    "phoenix.live_component.handle_event.stop" => ~w(duration_us),
    "goodbase.repo.query" => ~w(duration_us source operation),
    "goodbase.jobs.enqueue" => ~w(job),
    "goodbase.jobs.perform.stop" => ~w(duration_us job),
    "pgflow.worker.task.stop" => ~w(duration_us job)
  }

  @doc "List supported telemetry event names."
  @spec telemetry_events() :: [String.t()]
  def telemetry_events, do: Enum.sort(Map.keys(@telemetry))

  @doc "List the permitted scalar fields for a telemetry event."
  @spec allowed_fields(String.t()) :: [String.t()] | nil
  def allowed_fields(event), do: @telemetry[event]

  @doc "Validate filters without interpreting opaque positions."
  @spec normalize(term(), term()) :: {:ok, map()} | {:error, :invalid_request}
  def normalize("history.status", params) when params == %{}, do: {:ok, params}

  def normalize(op, %{"source" => source} = params) when source in @sources do
    if params?(op, source, params) do
      if op == "history.page", do: {:ok, Map.put_new(params, "limit", 20)}, else: {:ok, params}
    else
      {:error, :invalid_request}
    end
  end

  def normalize(_, _), do: {:error, :invalid_request}

  defp params?("history.get", source, %{"id" => id} = p), do: map_size(p) == 2 and id?(source, id)

  defp params?("history.context", source, %{"anchor" => id, "before" => b, "after" => a} = p),
    do: map_size(p) == 4 and b in 0..10 and a in 0..10 and id?(source, id)

  defp params?("history.page", source, p) when map_size(p) <= 9 do
    Enum.all?(p, fn
      {"source", _} -> true
      {"limit", n} -> n in 1..100
      {"cursor", token} -> cursor?(token)
      {"level", level} -> source != "telemetry" and level in @levels
      {"event", event} -> event_name?(event)
      {"account_id", id} -> source == "debug" and uuid?(id)
      {"correlation_id", id} -> correlation?(id)
      {key, value} when key in ~w(since until) -> instant?(value)
      _ -> false
    end) and ordered?(p)
  end

  defp params?(_, _, _), do: false

  defp ordered?(%{"since" => from, "until" => to}) do
    {:ok, first, _} = DateTime.from_iso8601(from)
    {:ok, last, _} = DateTime.from_iso8601(to)
    DateTime.compare(first, last) != :gt
  end

  defp ordered?(_), do: true

  defp instant?(value) do
    is_binary(value) and byte_size(value) in 20..32 and
      Regex.match?(~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?(?:Z|\+00:00)\z/, value) and
      match?({:ok, _, 0}, DateTime.from_iso8601(value))
  end

  defp uuid?(value),
    do:
      is_binary(value) and byte_size(value) == 36 and match?({:ok, ^value}, Ecto.UUID.cast(value))

  defp id?("debug", "d_" <> id), do: uuid?(id)
  defp id?("logger", "l_" <> n), do: sequence?(n)
  defp id?("telemetry", "t_" <> n), do: sequence?(n)
  defp id?(_, _), do: false

  defp sequence?(n),
    do:
      byte_size(n) in 1..16 and Regex.match?(~r/\A[1-9][0-9]*\z/, n) and
        Fields.count?(String.to_integer(n))

  defp cursor?(token),
    do: is_binary(token) and byte_size(token) in 1..1024 and String.valid?(token)

  defp level?("logger", level), do: level in @levels
  defp level?("debug", level), do: level in ~w(debug info warning error)
  defp level?(_, _), do: false
  defp event?("logger", event), do: event == "logger.message"
  defp event?("telemetry", event), do: Map.has_key?(@telemetry, event)

  defp event?("debug", event), do: event_name?(event)

  defp event_name?(event),
    do:
      is_binary(event) and byte_size(event) in 1..128 and
        Regex.match?(~r/\A[A-Za-z0-9_.:-]+\z/, event)

  defp correlation?(id),
    do: is_binary(id) and byte_size(id) in 1..128 and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, id)

  @doc "Enforce source-specific projections, counts, and coverage."
  @spec valid?(term(), term()) :: boolean()
  def valid?("history.status", %{"sources" => sources} = data) do
    map_size(data) == 1 and Fields.list?(sources, 3, &status?/1) and
      Enum.sort(Enum.map(sources, & &1["source"])) == Enum.sort(@sources)
  end

  def valid?("history.get", %{"source" => source, "record" => record} = data) do
    map_size(data) == 2 and record?(source, record)
  end

  def valid?(
        "history.page",
        %{
          "source" => source,
          "records" => records,
          "next_cursor" => cursor,
          "coverage" => coverage
        } = data
      ) do
    source in @sources and map_size(data) == 4 and coverage?(coverage) and
      (is_nil(cursor) or cursor?(cursor)) and Fields.list?(records, 100, &record?(source, &1))
  end

  def valid?(
        "history.context",
        %{
          "source" => source,
          "anchor" => anchor,
          "before" => b,
          "after" => a,
          "before_count" => bc,
          "after_count" => ac,
          "coverage" => coverage
        } = data
      ) do
    map_size(data) == 7 and coverage?(coverage) and record?(source, anchor) and
      Fields.list?(b, 10, &record?(source, &1)) and Fields.list?(a, 10, &record?(source, &1)) and
      bc == length(b) and ac == length(a) and
      length(Enum.uniq_by([anchor | b ++ a], & &1["id"])) == 1 + bc + ac
  end

  def valid?(_, _), do: false

  defp status?(
         %{
           "source" => source,
           "available" => available,
           "writer_enabled" => writer,
           "events" => events,
           "oldest_at" => oldest,
           "dropped" => dropped,
           "overwritten" => overwritten,
           "evicted" => evicted
         } = status
       ) do
    source in @sources and map_size(status) == 8 and is_boolean(available) and is_boolean(writer) and
      Fields.list?(events, 512, &event?(source, &1)) and (is_nil(oldest) or instant?(oldest)) and
      Enum.all?([dropped, overwritten, evicted], &counter?/1)
  end

  defp status?(_), do: false
  defp counter?(count), do: is_nil(count) or Fields.count?(count)

  defp coverage?(
         %{
           "partial" => partial,
           "gaps" => gaps,
           "dropped" => d,
           "overwritten" => o,
           "evicted" => e
         } = c
       ) do
    counts = [d, o, e]

    map_size(c) == 5 and Enum.all?(counts, &counter?/1) and
      Fields.list?(gaps, 8, &(&1 in @gaps)) and
      partial == (gaps != [] or Enum.any?(counts, &(&1 not in [nil, 0])))
  end

  defp coverage?(_), do: false

  defp record?(source, %{"source" => source, "event" => event} = row) when source in @sources do
    Fields.object?(row, %{
      "source" => &(&1 == source),
      "id" => &id?(source, &1),
      "at" => &instant?/1,
      "event" => &event?(source, &1),
      "level" => &(is_nil(&1) or level?(source, &1)),
      "correlation_id" => &(is_nil(&1) or correlation?(&1)),
      "message" => &(is_nil(&1) or (source == "logger" and text?(&1, 2048))),
      "fields" => &fields?(source, event, &1),
      "truncated" => &is_boolean/1
    }) and byte_size(Jason.encode!(row)) <= 4096
  end

  defp record?(_, _), do: false

  defp fields?("telemetry", event, fields) when is_map(fields) and map_size(fields) <= 3 do
    Enum.all?(fields, fn {key, value} ->
      key in allowed_fields(event) and scalar?(key, value)
    end)
  end

  defp fields?(_, _, fields), do: fields == %{}

  defp scalar?("duration_us", value), do: Fields.count?(value)
  defp scalar?("status", value), do: value in 100..599
  defp scalar?(_, value), do: text?(value, 256)

  defp text?(text, bound),
    do: is_binary(text) and byte_size(text) <= bound and String.valid?(text)
end
