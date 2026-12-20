defmodule GoodBase.Runtime.Observation.Store do
  @moduledoc """
  Single local observation writer. Cache ingress at attachment and pass only
  Event.stage/4 results to stage/2. Scans are for trusted in-VM readers.

  CUT calls schedule/3 instead of checkpoint/0 at open, retains the returned
  reference and uses close/1 for an explicit stop. For TTL and grace read
  checkpoint_at/1 at the scheduled epoch microsecond. Use the stop checkpoint
  directly for zero grace. Cancel after copying both bounds or abandoning the
  session. No writer callback into CUT is required.

  Control calls can fail with busy, timeout or recorder_restarted. The optional
  timeout is a remaining budget in milliseconds, capped at one second.
  """

  use GenServer

  alias GoodBase.Runtime.Observation.{Event, StoreContract}
  alias GoodBase.Runtime.Observation.Store.{Control, Deadlines, History, Ingress, TraceSink}

  @behaviour StoreContract
  @type failure :: {:error, :busy | :timeout | :recorder_restarted}
  @type checkpoint :: StoreContract.checkpoint()

  @doc "Starts the writer under the enabled generation. Limits can be reduced for tests."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl StoreContract
  def ingress, do: Control.ingress()

  @impl StoreContract
  def record_loss(handle, family, reason), do: Ingress.record_loss(handle, family, reason)

  @impl StoreContract
  def stage(%{epoch: epoch}, %Event{epoch: other}) when epoch != other,
    do: {:error, :recorder_restarted}

  def stage(
        handle,
        %Event{visibility: :public, bytes: bytes, payload: %{"kind" => kind} = data} = row
      )
      when bytes in 1..2048 and kind != "beam.call" and not is_map_key(data, "seq"),
      do: Ingress.insert(handle, row, nil)

  def stage(_, _), do: {:error, :fenced}

  @doc "Stages a validated Event.trace/3 point only after SINK approves its credit."
  @spec stage_trace(StoreContract.ingress(), Event.t(), reference()) ::
          :ok | {:error, :fenced | :recorder_restarted | :sink_backpressure}
  def stage_trace(%{epoch: epoch}, %Event{epoch: other}, _) when epoch != other,
    do: {:error, :recorder_restarted}

  def stage_trace(
        handle,
        %Event{
          visibility: {:trace, id},
          bytes: bytes,
          payload: %{"kind" => "beam.call", "attrs" => %{"trace_id" => id}} = data
        } = row,
        credit
      )
      when is_reference(credit) and bytes in 1..1024 and not is_map_key(data, "seq") do
    with :ok <- TraceSink.admit(handle.sink, credit, row), do: Ingress.insert(handle, row, credit)
  end

  def stage_trace(_, _, _), do: {:error, :fenced}

  @impl StoreContract
  def commit(row, now) do
    if Process.whereis(__MODULE__) == self(),
      do: History.append(row, now),
      else: {:error, :fenced}
  end

  @impl StoreContract
  def checkpoint(timeout \\ 1000), do: call(:checkpoint, timeout)

  @impl StoreContract
  def scan(query, timeout \\ 1000)

  def scan(%{epoch: epoch, after_seq: lower, through_seq: upper, limit: limit}, timeout)
      when is_integer(lower) and lower >= 0 and is_integer(upper) and upper >= lower and
             limit in 1..2000 do
    call({:scan, %{epoch: epoch, after_seq: lower, through_seq: upper, limit: limit}}, timeout)
  end

  def scan(_, _), do: {:error, :invalid_limit}

  @doc "Captures A,L and reserves the two scheduled boundaries atomically. Durations are in µs."
  @spec schedule(binary(), pos_integer(), non_neg_integer(), integer()) ::
          {:ok, checkpoint(), reference()} | {:error, :capacity} | failure()
  def schedule(epoch, ttl_us, grace_us, timeout \\ 1000)
      when ttl_us in 1..300_000_000 and grace_us in 0..5_000_000,
      do: call({:schedule, epoch, ttl_us, grace_us}, timeout)

  @doc "Freezes B,H once and moves grace to that close, preserving a TTL that already won."
  @spec close(reference(), integer()) ::
          {:ok, checkpoint()} | {:error, :checkpoint_lost} | failure()
  def close(ref, timeout \\ 1000) when is_reference(ref), do: call({:close, ref}, timeout)

  @doc "Releases a schedule, including its captured checkpoints."
  @spec cancel(reference(), integer()) :: :ok | failure()
  def cancel(ref, timeout \\ 1000) when is_reference(ref), do: call({:cancel, ref}, timeout)

  @doc """
  Returns the watermark immediately before a scheduled deadline. Without a
  reservation the retained commit times can recover the sequence only while
  its boundary survives. In that case pending and losses are upper estimates.
  """
  @spec checkpoint_at(non_neg_integer(), integer()) ::
          checkpoint() | {:error, :checkpoint_lost | :not_due} | failure()
  def checkpoint_at(at, timeout \\ 1000) when is_integer(at) and at >= 0,
    do: call({:at, at}, timeout)

  defp call(_, timeout) when timeout <= 0, do: {:error, :timeout}
  defp call(request, timeout), do: Control.call(request, min(timeout, 1000))

  @impl GenServer
  def init(opts) do
    handle = Ingress.new(Keyword.get(opts, :capacity, 512), opts[:trace_sink])

    History.new(
      handle.epoch,
      Keyword.get(opts, :max_count, 10_000),
      Keyword.get(opts, :max_bytes, 8_388_608),
      Keyword.get(opts, :max_age_us, 300_000_000)
    )

    origin = handle.origin_native

    clock =
      opts[:clock] ||
        fn ->
          System.convert_time_unit(System.monotonic_time() - origin, :native, :microsecond)
        end

    controls = Control.new(handle)
    Process.send_after(self(), :drain, 10)
    {:ok, %{handle: handle, controls: controls, clock: clock, deadlines: Deadlines.new()}}
  end

  @impl GenServer
  def handle_call(request, from, state) do
    {reply, state} = Control.run(state.controls, request, from, state, &control/2)
    {:reply, reply, state}
  end

  defp control(request, state) do
    {state, now} = advance(state)
    History.sweep(now)
    {reply, deadlines} = execute(request, state.handle, now, state.deadlines)
    finish(reply, %{state | deadlines: deadlines}, request)
  end

  defp finish({:ok, batch}, state, {:scan, query}) do
    {state, now} = advance(state)
    History.sweep(now)
    {{:ok, History.recheck(batch, query)}, state}
  end

  defp finish(reply, state, _), do: {reply, state}

  defp execute(:checkpoint, handle, now, deadlines),
    do: {Deadlines.snapshot(handle, now), deadlines}

  defp execute({:at, at}, handle, now, deadlines),
    do: {Deadlines.at(deadlines, handle, at, now), deadlines}

  defp execute({:schedule, epoch, ttl, grace}, %{epoch: epoch} = handle, now, deadlines),
    do: Deadlines.schedule(deadlines, Deadlines.snapshot(handle, now), ttl, grace)

  defp execute({:close, ref}, handle, now, deadlines),
    do: Deadlines.close(deadlines, ref, Deadlines.snapshot(handle, now))

  defp execute({:cancel, ref}, _, _, deadlines), do: {:ok, Deadlines.cancel(deadlines, ref)}

  defp execute({:scan, %{epoch: epoch} = query}, %{epoch: epoch}, _, deadlines),
    do: {{:ok, History.scan(query)}, deadlines}

  defp execute(_, _, _, deadlines), do: {{:error, :recorder_restarted}, deadlines}

  @impl GenServer
  def handle_info(:drain, state) do
    Control.reap(state.controls)
    {state, now} = advance(state)
    History.sweep(now)
    batch = Ingress.batch(state.handle)
    state = Enum.reduce(batch, state, &drain/2)
    Process.send_after(self(), :drain, if(length(batch) == 128, do: 0, else: 10))
    {:noreply, state}
  end

  defp advance(state) do
    now = state.clock.()
    deadlines = Deadlines.advance(state.deadlines, state.handle, now)
    {%{state | deadlines: deadlines}, now}
  end

  defp drain({ticket, slot}, state) do
    {state, now} = advance(state)
    [{^slot, {^ticket, row, credit}}] = :ets.take(state.handle.slots, slot)
    write(row, credit, now, state.handle.sink)
    state
  end

  defp write(%Event{visibility: :public} = row, nil, now, _), do: commit(row, now)

  defp write(%Event{visibility: {:trace, _}} = row, credit, now, sink)
       when is_reference(credit) do
    result = with :ok <- TraceSink.fence(sink, credit, row, now), do: commit(row, now)
    TraceSink.acknowledge(sink, credit, result)
  end

  defp write(_, _, _, _), do: {:error, :fenced}
end
