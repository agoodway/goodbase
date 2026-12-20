defmodule GoodBase.Runtime.Observation.Attachments.Pages do
  @moduledoc false

  alias GoodBase.Runtime.Observation.Store

  @doc """
  Returns page metadata and the acknowledgments to fetch in trace order.
  A cursor fixes the trace, page size and upper bound for 60 seconds.
  Use `{:resume, seq}` to start a fresh read at an inclusive history sequence.
  """
  def snapshot(run, secret, cursor, limit, now) do
    key = :crypto.mac(:hmac, :sha256, secret, run.trace_id)

    with {:ok, first, last, expires} <- bounds(cursor, limit, key, run.committed, now) do
      acks = for n <- first..min(first + limit - 1, last)//1, do: run.committed[n].ack
      next = first + length(acks)
      token = if next <= last, do: encode(key, <<next::16, last::16, limit, expires::64>>)
      {:ok, %{header: run.header, terminal: run.terminal, events: [], next_cursor: token}, acks}
    end
  end

  defp bounds(nil, _, _, committed, now), do: {:ok, 1, map_size(committed), now + 60_000_000}

  defp bounds({:resume, seq}, _, _, committed, now) do
    count = map_size(committed)
    first = Enum.find(1..count//1, count + 1, &(String.to_integer(committed[&1].ack.seq) >= seq))
    {:ok, first, count, now + 60_000_000}
  end

  defp bounds(cursor, limit, key, committed, now) when byte_size(cursor) == 60 do
    with {:ok, <<first::16, last::16, ^limit, expires::64, _::binary-size(32)>>} <-
           Base.url_decode64(cursor, padding: false),
         true <- expires > now and last <= map_size(committed),
         true <-
           :crypto.hash_equals(cursor, encode(key, <<first::16, last::16, limit, expires::64>>)) do
      {:ok, first, last, expires}
    else
      _ -> {:error, :not_found}
    end
  end

  defp bounds(_, _, _, _, _), do: {:error, :not_found}

  defp encode(key, data),
    do: Base.url_encode64(data <> :crypto.mac(:hmac, :sha256, key, data), padding: false)

  @doc """
  Loads the trace events in acknowledgment order. Reports eviction with the first
  surviving sequence and rejects missing or mismatched events.
  """
  def fetch(page, [], _, _), do: {:ok, page}

  def fetch(page, acks, ctx, trace) do
    first = String.to_integer(hd(acks).seq)
    last = String.to_integer(List.last(acks).seq)
    query = %{epoch: ctx.epoch, after_seq: first - 1, through_seq: last, limit: 2000}

    with {:ok, records} <- scan(query, trace, %{}, first, ctx),
         events = Enum.map(acks, &records[&1.seq]),
         true <- Enum.zip_with(acks, events, &matches?/2) |> Enum.all?() do
      {:ok, %{page | events: events}}
    else
      false -> {:error, :fenced}
      error -> error
    end
  end

  defp matches?(ack, event) do
    event != nil and event["event_id"] == ack.event_id and event["span_id"] == ack.span_id and
      event["attrs"]["trace_seq"] == ack.trace_seq
  end

  defp scan(query, trace, records, first, ctx) do
    case Store.scan(query, timeout(ctx)) do
      {:ok, %{evicted_through: n}} when n >= first ->
        {:error, {:history_evicted, n + 1}}

      {:ok, batch} ->
        records =
          for %{visibility: {:trace, ^trace}, payload: event} <- batch.rows,
              into: records,
              do: {event["seq"], event}

        advance(batch.examined_through, query, trace, records, first, ctx)

      {:error, :recorder_restarted} = error ->
        error

      _ ->
        {:error, :busy}
    end
  end

  defp advance(last, %{through_seq: last}, _, records, _, _), do: {:ok, records}

  defp advance(last, query, trace, records, first, ctx) when last > query.after_seq,
    do: scan(%{query | after_seq: last}, trace, records, first, ctx)

  defp advance(_, _, _, _, _, _), do: {:error, :fenced}

  defp timeout(ctx) do
    with {:ok, %{epoch: epoch, origin_native: origin}} when epoch == ctx.epoch <- Store.ingress() do
      now = System.convert_time_unit(System.monotonic_time() - origin, :native, :microsecond)
      div(ctx.deadline_us - now, 1000)
    else
      _ -> 0
    end
  end
end
