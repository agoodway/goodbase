defmodule GoodBase.Runtime.History.Store do
  @moduledoc """
  One generation owns fixed ingress slots and a sequence-ordered table for each source.
  Each lane wraps independently. Empty slots keep their last stamp so delayed
  producers cannot resurrect an older event after a drain.
  Only the owner drains slots, assigns IDs and evicts rows.
  """
  use GenServer

  alias GoodBase.Runtime.History.{Cursor, Page}

  @sources ~w(logger telemetry)
  @ticket 1
  @ordinary 6
  @priority 7
  @max_bytes 64 * 1024 * 1024
  @row_bytes 4096
  @ttl 30 * 60 * 1000
  @budget 46 * 1024
  @word :erlang.system_info(:wordsize)

  @doc "Supported terminal and point events for the telemetry subscription."
  @spec events() :: [binary()]
  def events, do: Page.telemetry_events()

  @doc "Starts an empty recorder with a new signing key."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Shared signing key for this generation's memory and database readers."
  @spec key() :: binary()
  def key, do: :ets.lookup_element(__MODULE__, :key, 2)

  @doc "Public fingerprint of the recorder generation."
  @spec generation() :: binary()
  def generation,
    do: :crypto.hash(:sha256, key()) |> binary_part(0, 16) |> Base.encode16(case: :lower)

  @doc "Stages one projected record without waiting on the owner."
  @spec offer(map()) :: :ok | {:error, atom()}
  def offer(%{"source" => source, "at" => at} = row) when source in @sources do
    {slots, capacity, counters, clock} = :ets.lookup_element(__MODULE__, :ingress, 2)

    with {:ok, dt, 0} <- DateTime.from_iso8601(at),
         {:ok, json} when byte_size(json) <= @row_bytes - 32 <-
           Jason.encode(Map.delete(row, "id")) do
      reserved = if capacity > 1, do: max(1, div(capacity, 8)), else: 0
      ordinary = capacity - reserved

      {lane, offset, width} =
        if reserved > 0 and priority?(row),
          do: {@priority, ordinary, reserved},
          else: {@ordinary, 0, ordinary}

      ts = clock.()
      stamp = :atomics.add_get(counters, lane, 1)
      ticket = :atomics.add_get(counters, @ticket, 1)
      item = {ticket, ts, source, DateTime.to_unix(dt, :microsecond), :binary.copy(json)}
      replace(slots, counters, offset + rem(stamp, width), stamp, source, item)
    else
      _ -> drop(counters, source, :oversize)
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  defp priority?(%{"source" => "telemetry", "event" => event}),
    do: String.ends_with?(event, ".exception")

  defp priority?(row), do: row["level"] in ~w(warning error critical alert emergency)

  # A concurrent drain or wrap invalidates the snapshot. Retry only if another
  # writer made progress, and charge the source of the displaced event.
  defp replace(slots, counters, slot, stamp, source, item) do
    [{_, previous, owner, _}] = :ets.lookup(slots, slot)

    cond do
      previous >= stamp -> overwritten(counters, source)
      swap(slots, slot, previous, owner, stamp, source, item) -> overwritten(counters, owner)
      true -> replace(slots, counters, slot, stamp, source, item)
    end
  end

  defp swap(slots, slot, previous, owner, stamp, source, item) do
    :ets.select_replace(slots, [
      {{slot, previous, owner, :_}, [], [{{slot, stamp, source, {:const, item}}}]}
    ]) == 1
  end

  defp overwritten(_, nil), do: :ok
  defp overwritten(counters, source), do: :atomics.add(counters, index(:overwritten, source), 1)

  defp index(:dropped, "logger"), do: 2
  defp index(:dropped, "telemetry"), do: 3
  defp index(:overwritten, "logger"), do: 4
  defp index(:overwritten, "telemetry"), do: 5

  defp drop(counters, source, reason) do
    :atomics.add(counters, index(:dropped, source), 1)
    {:error, reason}
  end

  @typep result :: {:ok, map()} | {:error, atom()}
  @doc "Reports source inventory, retained time and loss counters."
  @spec status() :: result()
  def status, do: call(:status, now() + 750)

  @doc "Reads a descending page pinned at the first publication boundary."
  @spec page(map(), integer()) :: result()
  def page(params, deadline), do: call({:page, params}, deadline)

  @doc "Fetches a single retained record by ID."
  @spec get(binary(), integer()) :: result()
  def get(id, deadline), do: call({:get, id}, deadline)

  @doc "Seeks chronologically adjacent records on both sides of the anchor."
  @spec context(binary(), integer(), integer(), integer()) :: result()
  def context(id, before_count, after_count, deadline),
    do: call({:context, id, before_count, after_count}, deadline)

  defp now, do: System.monotonic_time(:millisecond)

  defp call(op, deadline) do
    remaining = deadline - now()

    if remaining > 0,
      do: GenServer.call(__MODULE__, {op, deadline}, remaining),
      else: {:error, :timeout}
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :unavailable}
  end

  @impl true
  def init(opts) do
    clock = Keyword.get(opts, :clock, &now/0)
    capacity = Keyword.get(opts, :pending, 1024) |> max(1) |> min(1024)
    counters = :atomics.new(@priority, [])
    slots = :ets.new(:pending, [:public, :set])
    for slot <- 0..(capacity - 1), do: :ets.insert(slots, {slot, 0, nil, nil})
    :ets.new(__MODULE__, [:named_table, :protected])
    :ets.insert(__MODULE__, {:key, :crypto.strong_rand_bytes(32)})

    tables =
      Map.new(@sources, fn source -> {source, :ets.new(:rows, [:ordered_set, :private])} end)

    :ets.insert(__MODULE__, {:ingress, {slots, capacity, counters, clock}})
    schedule()

    {:ok,
     %{
       tables: tables,
       slots: slots,
       counters: counters,
       clock: clock,
       seq: 0,
       max_rows: min(50_000, Keyword.get(opts, :max_rows, 50_000)),
       reserve: capacity * (@row_bytes + 1024) + 16_384,
       bytes: 0,
       evicted: %{"logger" => 0, "telemetry" => 0},
       last: %{},
       regressions: MapSet.new()
     }}
  end

  defp schedule, do: Process.send_after(self(), :flush, 25)

  @impl true
  def handle_info(:flush, state) do
    state = flush(state)
    schedule()
    {:noreply, state}
  end

  @impl true
  def handle_call({op, deadline}, _, state) do
    state = flush(state)
    result = if deadline > now(), do: read(op, state, deadline), else: {:error, :timeout}
    {:reply, result, state}
  end

  defp flush(state) do
    cutoff = state.clock.() - @ttl
    current = prune(state, cutoff, 0)

    :ets.select(state.slots, [{{:_, :_, :"$1", :_}, [{:"/=", :"$1", nil}], [:"$_"]}])
    |> Enum.sort_by(fn {_, _, _, {ticket, _, _, _, _}} -> ticket end)
    |> Enum.reduce(current, fn {slot, stamp, source, item}, acc ->
      if swap(state.slots, slot, stamp, source, stamp, nil, nil),
        do: publish(acc, item, cutoff),
        else: acc
    end)
  end

  defp publish(state, {_, ts, source, wall, json}, cutoff) do
    state = prune(state, cutoff, byte_size(json) + 1024)

    cond do
      ts <= cutoff ->
        evicted(state, source)

      charged(state) + byte_size(json) + 1024 > @max_bytes ->
        drop(state.counters, source, :busy)
        state

      true ->
        sequence = state.seq + 1
        :ets.insert(state.tables[source], {sequence, state.clock.(), wall, json})

        regressions =
          if wall < Map.get(state.last, source, wall),
            do: MapSet.put(state.regressions, source),
            else: state.regressions

        %{
          state
          | seq: sequence,
            regressions: regressions,
            last: Map.put(state.last, source, wall),
            bytes: state.bytes + byte_size(json)
        }
    end
  end

  defp charged(state) do
    words =
      Enum.sum(
        for table <- [__MODULE__, state.slots | Map.values(state.tables)],
            do: :ets.info(table, :memory)
      )

    words * @word + state.bytes + state.reserve
  end

  defp prune(state, cutoff, extra) do
    count = Enum.sum(for table <- Map.values(state.tables), do: :ets.info(table, :size))
    full = extra > 0 and (count >= state.max_rows or charged(state) + extra > @max_bytes)

    case oldest(state) do
      {seq, source, ts, json} when ts <= cutoff or full ->
        :ets.delete(state.tables[source], seq)
        %{state | bytes: state.bytes - byte_size(json)} |> evicted(source) |> prune(cutoff, extra)

      _ ->
        state
    end
  end

  defp oldest(state) do
    for {source, table} <- state.tables,
        {seq, ts, _, json} <- :ets.lookup(table, :ets.first(table)) do
      {seq, source, ts, json}
    end
    |> Enum.min(fn -> nil end)
  end

  defp evicted(state, source), do: update_in(state.evicted[source], &(&1 + 1))

  defp read(:status, state, _) do
    sources =
      for source <- @sources do
        table = state.tables[source]
        first = lookup(table, source, :ets.first(table))

        %{
          "source" => source,
          "available" => true,
          "writer_enabled" => true,
          "oldest_at" => first["at"],
          "events" => if(source == "logger", do: ["logger.message"], else: events()),
          "evicted" => state.evicted[source],
          "overwritten" => :atomics.get(state.counters, index(:overwritten, source)),
          "dropped" => :atomics.get(state.counters, index(:dropped, source))
        }
      end

    {:ok, %{"sources" => sources}}
  end

  defp read({:get, id}, state, _) do
    with {:ok, source, _, record} <- find(state, id),
         do: {:ok, %{"source" => source, "record" => record}}
  end

  defp read({:context, id, b, a}, state, _) do
    with {:ok, source, seq, record} <- find(state, id) do
      table = state.tables[source]

      {before_rows, bytes} =
        neighbors(table, source, seq, b, &:ets.prev/2, [], @budget - @row_bytes)

      {after_rows, _} = neighbors(table, source, seq, a, &:ets.next/2, [], bytes)

      gaps =
        []
        |> gap(length(before_rows) < b, "before_missing")
        |> gap(length(after_rows) < a, "after_missing")

      {:ok,
       %{
         "source" => source,
         "anchor" => record,
         "before" => before_rows,
         "after" => Enum.reverse(after_rows),
         "before_count" => length(before_rows),
         "after_count" => length(after_rows),
         "coverage" => coverage(state, source, gaps)
       }}
    end
  end

  defp read({:page, %{"source" => source} = params}, state, deadline) do
    table = state.tables[source]
    limit = Map.get(params, "limit", 20)
    filters = Map.drop(params, ~w(cursor source limit))

    digest =
      :crypto.hash(:sha256, :erlang.term_to_binary(filters, [:deterministic]))
      |> Base.encode16(case: :lower)

    binding = %{
      "source" => source,
      "limit" => limit,
      "filter_digest" => digest,
      "runtime_id" => generation(),
      "version" => 1
    }

    with {:ok, pos} <- position(params["cursor"], binding, state.seq) do
      query = %{
        table: table,
        source: source,
        deadline: deadline,
        limit: limit,
        filters: Map.drop(filters, ~w(since until)),
        since: timestamp(filters["since"]),
        until: timestamp(filters["until"])
      }

      scan(query, pos, [], @budget, 1000)
      |> page_result(state, source)
    end
  end

  defp position(nil, binding, seq),
    do: {:ok, Map.merge(binding, %{"upper" => seq, "last" => seq + 1})}

  defp position(token, binding, _) do
    with {:ok, pos} <- Cursor.decode(token, key()),
         true <- Map.drop(pos, ~w(last upper)) == binding do
      {:ok, pos}
    else
      false -> {:error, :invalid_cursor}
      error -> error
    end
  end

  defp timestamp(nil), do: nil

  defp timestamp(value) do
    {:ok, dt, 0} = DateTime.from_iso8601(value)
    DateTime.to_unix(dt, :microsecond)
  end

  defp scan(query, pos, rows, bytes, left) do
    seq = :ets.prev(query.table, pos["last"])

    cond do
      seq == :"$end_of_table" ->
        {rows, nil, []}

      now() >= query.deadline ->
        {:error, :timeout}

      left == 0 or length(rows) == query.limit ->
        {rows, Cursor.encode(pos, key()), []}

      true ->
        [{_, _, wall, json}] = :ets.lookup(query.table, seq)
        record = decode(query.source, seq, json)
        next = %{pos | "last" => seq}
        size = byte_size(json) + 32

        cond do
          not matches?(query, wall, record) -> scan(query, next, rows, bytes, left - 1)
          size > bytes -> {rows, Cursor.encode(pos, key()), ["byte_limit"]}
          true -> scan(query, next, [record | rows], bytes - size, left - 1)
        end
    end
  end

  defp matches?(query, wall, record) do
    (is_nil(query.since) or wall >= query.since) and (is_nil(query.until) or wall <= query.until) and
      Enum.all?(query.filters, fn {k, v} -> record[k] == v end)
  end

  defp page_result({:error, _} = error, _, _), do: error

  defp page_result({rows, cursor, gaps}, state, source) do
    {:ok,
     %{
       "source" => source,
       "records" => Enum.reverse(rows),
       "next_cursor" => cursor,
       "coverage" => coverage(state, source, gaps)
     }}
  end

  defp coverage(state, source, gaps) do
    overwritten = :atomics.get(state.counters, index(:overwritten, source))
    dropped = :atomics.get(state.counters, index(:dropped, source))
    evicted = state.evicted[source]

    gaps =
      gaps
      |> gap(overwritten > 0, "overwritten")
      |> gap(dropped > 0, "dropped")
      |> gap(evicted > 0, "evicted")
      |> gap(MapSet.member?(state.regressions, source), "clock_regression")

    %{
      "partial" => gaps != [],
      "gaps" => gaps,
      "dropped" => dropped,
      "overwritten" => overwritten,
      "evicted" => evicted
    }
  end

  defp gap(gaps, true, code), do: [code | gaps]
  defp gap(gaps, false, _), do: gaps

  defp find(state, <<prefix, "_", number::binary>>) when prefix in [?l, ?t] do
    source = if prefix == ?l, do: "logger", else: "telemetry"
    seq = String.to_integer(number)

    case lookup(state.tables[source], source, seq) do
      nil -> {:error, :not_found}
      row -> {:ok, source, seq, row}
    end
  end

  defp neighbors(_, _, _, 0, _, rows, bytes), do: {rows, bytes}

  defp neighbors(table, source, seq, count, seek, rows, bytes) do
    next = seek.(table, seq)

    case :ets.lookup(table, next) do
      [{_, _, _, json}] when byte_size(json) + 32 <= bytes ->
        neighbors(
          table,
          source,
          next,
          count - 1,
          seek,
          [decode(source, next, json) | rows],
          bytes - byte_size(json) - 32
        )

      _ ->
        {rows, bytes}
    end
  end

  defp lookup(table, source, seq) do
    case :ets.lookup(table, seq) do
      [{_, _, _, json}] -> decode(source, seq, json)
      [] -> nil
    end
  end

  defp decode(source, seq, json),
    do: Map.put(Jason.decode!(json), "id", String.first(source) <> "_" <> Integer.to_string(seq))
end
