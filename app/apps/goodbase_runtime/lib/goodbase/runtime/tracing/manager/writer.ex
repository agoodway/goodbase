defmodule GoodBase.Runtime.Tracing.Manager.Writer do
  @moduledoc false

  alias GoodBase.Runtime.Tracing.Backend

  @slots div(256 * 1024, 1024)

  @doc "Returns the event limit when each entry reserves 1 KiB of the 256 KiB trace budget."
  @spec capacity() :: pos_integer()
  def capacity, do: @slots

  @doc "Starts a linked lease writer and returns its PID, monitor and shared per-definition commit counters."
  @spec start(map(), map(), list()) :: map()
  def start(config, lease, defs) do
    table = Map.new(Enum.with_index(defs, 1), fn {d, i} -> {d.mfa, {i, d.public["id"]}} end)
    counts = :atomics.new(map_size(table), signed: false)

    state = %{
      sink: config.sink,
      backend: config.backend,
      lease: lease,
      table: table,
      counts: counts
    }

    {pid, monitor} = :erlang.spawn_opt(fn -> await(state) end, [:link, :monitor])
    %{pid: pid, monitor: monitor, counts: counts}
  end

  defp await(state) do
    receive do
      {:begin, run} -> loop(state, run, 1)
    end
  end

  defp loop(state, run, next) do
    receive do
      {Backend, ^run, {:batch, ref, entries}} ->
        status = write(state, entries, next)
        state.backend.ack(run, ref, status)
        if status == :ok, do: loop(state, run, next + length(entries)), else: await(state)
    end
  end

  defp write(state, entries, next) do
    deadline = now(state.lease) + 100_000
    points = Enum.with_index(entries, next) |> Enum.map(&point(state, &1))

    if next + length(points) - 1 <= @slots do
      points
      |> Enum.chunk_every(state.lease.credits)
      |> Enum.reduce_while(:ok, fn chunk, _ -> write_chunk(state, chunk, deadline) end)
    else
      :byte_limit
    end
  catch
    :throw, :sink_backpressure -> :sink_backpressure
    _, _ -> :writer_down
  end

  defp write_chunk(state, chunk, deadline) do
    case append(state, chunk, deadline) do
      :ok -> {:cont, :ok}
      reason -> {:halt, reason}
    end
  end

  defp point(state, {%{mfa: mfa, native_time: time, trace_seq: seq}, seq}) do
    {index, id} = Map.fetch!(state.table, mfa)
    {index, %{trace_seq: seq, definition_id: id, mono_us: offset(state.lease, time)}}
  end

  defp append(state, points, deadline) do
    batch = Enum.map(points, &elem(&1, 1))

    if now(state.lease) >= deadline, do: throw(:sink_backpressure)

    case state.sink.append(state.lease, batch, deadline) do
      {:ok, acks} when length(acks) == length(batch) ->
        true = Enum.map(batch, & &1.trace_seq) == Enum.map(acks, & &1.trace_seq)
        Enum.each(points, fn {index, _} -> :atomics.add(state.counts, index, 1) end)

        if now(state.lease) <= deadline, do: :ok, else: :sink_backpressure

      {:error, :recorder_restarted} ->
        :recorder_reset

      _ ->
        :sink_backpressure
    end
  end

  @doc "Returns the current monotonic time in microseconds since the recorder epoch began."
  @spec now(map()) :: integer()
  def now(clock), do: offset(clock, System.monotonic_time())

  @doc "Converts native monotonic time to microseconds from the recorder origin, preserving `nil`."
  @spec offset(map(), integer() | nil) :: integer() | nil
  def offset(_, nil), do: nil

  def offset(clock, time),
    do: System.convert_time_unit(time - clock.origin_native, :native, :microsecond)
end
