defmodule GoodBase.Observability.Collector do
  @moduledoc """
  Node-local totals for every operation `GoodBase.Features.observed/0` lists,
  read once at start, so the catalog must be published first. Rows are keyed
  by the operation's slot in that catalog, and names reach a minute only from
  it, never from event metadata.
  Only the owner allocates and seals UTC minutes. Each handler holds a
  generation-specific table reference, so an in-flight callback can never
  write into a replacement collector after a crash.

  Coverage is conservative: startup, clock discontinuities and handler gaps
  mark affected minutes partial. Loss counters are cumulative for this worker,
  not corrections to already frozen minutes.
  """
  use GenServer

  alias GoodBase.Features
  alias GoodBase.Features.Catalog
  alias GoodBase.Observability.{Batch, Histogram}

  @stops GoodBase.Instrumentation.outcomes()
  @outcomes [:exception | @stops]
  @events [[:goodbase, :operation, :stop], [:goodbase, :operation, :exception]]
  @failure [:telemetry, :handler, :failure]
  @operations {__MODULE__, :operations}
  @monitor {__MODULE__, :monitor}
  @capacity 5
  @gap_capacity 32
  @key 1
  @count 2
  @timed_count 3
  @sum_us 4
  @first_bin 5
  @bin_count 61
  @row_width @first_bin - 1 + @bin_count

  # Reserve 4 KiB per series (operation and outcome) in two open windows, the
  # queue, writer and serialization copies. Leave 1 MiB for table overhead and
  # loss metadata. A series with an 80-byte name and every counter at its
  # maximum measured 697 bytes in ETS, 1,177 on the heap and 979 serialized.
  @series Catalog.limit() * length(@outcomes)
  @reserved_bytes @series * (@capacity + 5) * 4_096 + 1_048_576
  if @series > 512 or @reserved_bytes > 16 * 1_048_576 do
    raise "observability collector exceeds the per-node budget"
  end

  @doc "Starts the single node collector. Both injectable clocks return whole seconds."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Checks subscriptions and advances the open window, also done every second."
  @spec tick() :: :ok
  def tick, do: GenServer.call(__MODULE__, :tick)

  @doc "Reserves an immutable batch until ack/1 receives its unique batch_id."
  @spec checkout() :: {:ok, map(), list()} | :empty
  def checkout, do: checkout(:normal)

  @doc "Drains late losses independently on capacity denial, or seals the final partial on shutdown."
  @spec checkout(:normal | :gaps | :shutdown) :: {:ok, map(), list()} | :empty
  def checkout(mode), do: GenServer.call(__MODULE__, {:checkout, mode})

  @doc "Releases only the matching reservation, never one from a replacement collector."
  @spec ack(String.t()) :: :ok
  def ack(batch_id) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.call(pid, {:ack, batch_id})
    end
  end

  @doc "Returns current coverage, queue depth and bounded loss diagnostics."
  @spec status() :: map()
  def status, do: GenServer.call(__MODULE__, :status)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    clock = Keyword.get(opts, :clock, fn -> System.system_time(:second) end)
    monotonic = Keyword.get(opts, :monotonic, fn -> System.monotonic_time(:second) end)
    now = clock.()
    minute = div(now, 60)
    operations = operations(Features.observed())
    table = :ets.new(__MODULE__, [:public, write_concurrency: true])
    allocate(table, minute, operations)
    allocate(table, minute + 1, operations)
    intervals = :ets.new(:intervals, [:public])
    :ets.insert(intervals, {:gaps, []})

    config = %{
      table: table,
      clock: clock,
      loss: :counters.new(2, []),
      intervals: intervals
    }

    state = %{
      collector_id: Ecto.UUID.generate(),
      build_id: GoodBase.Instrumentation.build_id(),
      # Kept here, not in config, which telemetry copies on every event.
      operations: operations,
      config: config,
      monotonic: monotonic,
      offset: now - monotonic.(),
      last_tick: now,
      minute: minute,
      coverage: :partial,
      loss: loss(config),
      frozen: [],
      outstanding: nil,
      late: nil,
      evictions: 0,
      skipped_minutes: 0,
      detachments: 0,
      clock_jumps: 0
    }

    detach()
    state = advance(state, :startup)
    Process.send_after(self(), :tick, 1_000)
    {:ok, state}
  end

  @impl true
  def terminate(_, _), do: detach()

  @impl true
  def handle_info(:tick, state) do
    state = advance(state)
    Process.send_after(self(), :tick, 1_000)
    {:noreply, state}
  end

  @impl true
  def handle_call({:ack, id}, _, %{outstanding: %{batch_id: id}} = state),
    do: {:reply, :ok, %{state | outstanding: nil}}

  def handle_call({:ack, id}, _, %{late: %{batch_id: id}} = state),
    do: {:reply, :ok, %{state | late: nil}}

  def handle_call({:ack, _}, _, state), do: {:reply, :ok, state}

  def handle_call(:tick, _, state), do: {:reply, :ok, advance(state)}

  def handle_call({:checkout, _}, _, %{late: batch} = state) when not is_nil(batch),
    do: reply_batch(state, batch)

  def handle_call({:checkout, :gaps}, _, state), do: reserve_gaps(state, :late)

  def handle_call({:checkout, _}, _, %{outstanding: batch} = state) when not is_nil(batch),
    do: reply_batch(state, batch)

  def handle_call({:checkout, _}, _, %{frozen: [_ | _]} = state), do: reserve_minute(state)

  def handle_call({:checkout, :shutdown}, _, state) do
    state = advance(state)

    cond do
      state.frozen != [] -> reserve_minute(state)
      state.minute > div(state.last_tick, 60) -> reserve_gaps(state, :outstanding)
      true -> reserve_final(state)
    end
  end

  def handle_call({:checkout, :normal}, _, state), do: reserve_gaps(state, :outstanding)

  def handle_call(:status, _, state) do
    status =
      state
      |> Map.take([
        :collector_id,
        :build_id,
        :coverage,
        :evictions,
        :skipped_minutes,
        :detachments,
        :clock_jumps
      ])
      |> Map.merge(loss(state.config))
      |> Map.put(
        :invalid_intervals,
        utc_gaps(:ets.lookup_element(state.config.intervals, :gaps, 2))
      )
      |> Map.merge(%{minute: utc(state.minute), queued: length(state.frozen)})

    {:reply, status, state}
  end

  defp drain(state), do: utc_gaps(update_gaps(state.config.intervals, fn _ -> [] end))

  defp reserve_gaps(state, slot) do
    case drain(state) do
      [] ->
        {:reply, :empty, state}

      gaps ->
        snapshot = %{
          minute: utc(state.minute - 1),
          collector_id: state.collector_id,
          build_id: state.build_id,
          coverage: :partial,
          rows: [],
          gaps_only: true
        }

        batch = Batch.new(snapshot, gaps)
        reply_batch(Map.replace!(state, slot, batch), batch)
    end
  end

  defp reserve_minute(%{frozen: [first | rest]} = state) do
    batch = Batch.new(first, drain(state))
    reply_batch(%{state | frozen: rest, outstanding: batch}, batch)
  end

  defp reserve_final(state) do
    # Move past the consumed slot so a subsequent tick cannot seal it again.
    state = freeze(%{state | coverage: :partial}, state.minute)
    [current] = state.frozen
    allocate(state.config.table, state.minute + 2, state.operations)

    reserve_minute(%{
      state
      | minute: state.minute + 1,
        frozen: [Map.put(current, :shutdown, true)]
    })
  end

  defp reply_batch(state, batch), do: {:reply, {:ok, batch, batch.gaps}, state}

  @doc false
  @spec handle_event(list(), map(), map(), map()) :: :ok
  def handle_event(@failure, _, %{handler_id: id}, config) when id in [@operations, @monitor],
    do: :counters.add(config.loss, 2, 1)

  def handle_event(
        [:goodbase, :operation, phase],
        measurements,
        %{
          name: name,
          version: 1,
          revision: revision,
          impersonating?: false,
          outcome: outcome
        },
        config
      )
      when (phase == :stop and outcome in @stops) or
             (phase == :exception and outcome == :exception) do
    case Features.slot(name, revision) do
      {:ok, slot} -> count(config, slot, outcome, measurements)
      :error -> :ok
    end
  end

  def handle_event(_, _, _, _), do: :ok

  defp count(config, slot, outcome, measurements) do
    minute = div(config.clock.(), 60)
    # No default row: take/2 either includes this entire update or wins the race.
    try do
      :ets.update_counter(config.table, {minute, slot, outcome}, increments(measurements))
      :ok
    rescue
      ArgumentError ->
        invalidate(config, minute, minute + 1)
        :counters.add(config.loss, 1, 1)
    end
  end

  defp increments(%{duration: duration}) when duration in 0..9_223_372_036_854_775_807 do
    us = System.convert_time_unit(duration, :native, :microsecond)
    [{@count, 1}, {@timed_count, 1}, {@sum_us, us}, {@first_bin + Histogram.index(us), 1}]
  end

  defp increments(_), do: [{@count, 1}]

  # Operations in slot order, so a slot is the operation's index.
  defp operations(observed) do
    observed |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))
  end

  defp allocate(table, minute, operations) do
    for slot <- 0..(length(operations) - 1)//1, outcome <- @outcomes do
      row = :erlang.make_tuple(@row_width, 0, [{@key, {minute, slot, outcome}}])
      true = :ets.insert_new(table, row)
    end
  end

  defp advance(state, phase \\ :tick) do
    before = if phase == :startup, do: state.last_tick, else: state.config.clock.()
    attached = attach(state.config)
    now = state.config.clock.()
    offset = now - state.monotonic.()
    minute = max(state.minute, div(max(before, now), 60))
    jump = clock_jump?(state, offset, before, now)
    detached = attached and phase == :tick
    loss = loss(state.config)
    gap = detached or jump or coverage_gap?(state, minute, loss, phase)

    if gap do
      invalidate(state.config, min(state.minute, div(min(before, now), 60)), minute + 1)
    end

    state = %{state | offset: offset, last_tick: now, loss: loss}
    state = record_coverage(state, detached, jump, gap)
    if minute > state.minute, do: rotate(state, minute, gap), else: state
  end

  defp clock_jump?(state, offset, before, now) do
    abs(offset - state.offset) > 1 or before < state.last_tick or now < before
  end

  defp record_coverage(state, detached, jump, gap) do
    %{
      state
      | detachments: state.detachments + if(detached, do: 1, else: 0),
        clock_jumps: state.clock_jumps + if(jump, do: 1, else: 0),
        coverage: if(gap, do: :partial, else: state.coverage)
    }
  end

  defp coverage_gap?(state, minute, loss, phase) do
    (phase == :startup and minute > state.minute) or minute > state.minute + 1 or
      loss.handler_failures != state.loss.handler_failures
  end

  defp rotate(state, minute, gap) do
    state = freeze(state, state.minute)
    skipped = minute - state.minute - 1

    state =
      if skipped > 0 do
        state = freeze(state, state.minute + 1)
        allocate(state.config.table, minute, state.operations)
        state
      else
        state
      end

    allocate(state.config.table, minute + 1, state.operations)

    %{
      state
      | minute: minute,
        coverage: if(gap, do: :partial, else: :complete),
        skipped_minutes: state.skipped_minutes + max(0, skipped - 1)
    }
  end

  defp freeze(state, minute) do
    rows =
      for {{name, revision}, slot} <- Enum.with_index(state.operations),
          outcome <- @outcomes,
          row <- :ets.take(state.config.table, {minute, slot, outcome}),
          elem(row, @count - 1) > 0 do
        [_, count, timed_count, sum_us | bins] = Tuple.to_list(row)

        %{
          metric: "operation",
          subject: name,
          revision: revision,
          layout: 1,
          outcome: Atom.to_string(outcome),
          count: count,
          timed_count: timed_count,
          sum_us: sum_us,
          bins: bins
        }
      end

    frozen = %{
      collector_id: state.collector_id,
      build_id: state.build_id,
      minute: utc(minute),
      coverage: state.coverage,
      operations: state.operations,
      rows: rows
    }

    if length(state.frozen) == @capacity do
      evicted = div(DateTime.to_unix(hd(state.frozen).minute), 60)
      invalidate(state.config, evicted, evicted + 1)
      %{state | frozen: tl(state.frozen) ++ [frozen], evictions: state.evictions + 1}
    else
      %{state | frozen: state.frozen ++ [frozen]}
    end
  end

  defp utc(minute), do: DateTime.from_unix!(minute * 60)

  defp invalidate(%{intervals: table}, first, last) do
    update_gaps(table, &insert_gap(&1, first, last))
  rescue
    ArgumentError -> :ok
  end

  defp insert_gap(gaps, first, last) do
    if Enum.any?(gaps, fn {a, b} -> a <= first and b >= last end) do
      gaps
    else
      bound_gaps(Enum.sort([{first, last} | gaps]))
    end
  end

  # A late callback and a drain compete for the same snapshot; the loser retries.
  defp update_gaps(table, change) do
    old = :ets.lookup_element(table, :gaps, 2)
    new = change.(old)

    if new == old or
         :ets.select_replace(table, [{{:gaps, old}, [], [{:const, {:gaps, new}}]}]) == 1 do
      old
    else
      update_gaps(table, change)
    end
  end

  defp bound_gaps(gaps) when length(gaps) <= @gap_capacity, do: gaps

  defp bound_gaps([{first, a}, {_, b} | rest]), do: [{first, max(a, b)} | rest]

  defp utc_gaps(gaps), do: Enum.map(gaps, fn {first, last} -> {utc(first), utc(last)} end)

  defp loss(config) do
    %{dropped: :counters.get(config.loss, 1), handler_failures: :counters.get(config.loss, 2)}
  end

  defp attach(config) do
    monitor = :telemetry.attach(@monitor, @failure, &__MODULE__.handle_event/4, config)
    operations = :telemetry.attach_many(@operations, @events, &__MODULE__.handle_event/4, config)
    monitor == :ok or operations == :ok
  end

  defp detach do
    :telemetry.detach(@operations)
    :telemetry.detach(@monitor)
    :ok
  end
end
