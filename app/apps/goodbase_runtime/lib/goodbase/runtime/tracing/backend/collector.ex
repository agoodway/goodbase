defmodule GoodBase.Runtime.Tracing.Backend.Collector do
  @moduledoc false

  alias GoodBase.Runtime.Tracing.Backend.Counters

  @heap_limit %{size: 256 * 1024, kill: true, error_logger: false}
  @rate_window System.convert_time_unit(100, :millisecond, :native)

  @doc "Returns a linked collector PID that waits for the guard to open the capture window before batching calls."
  @spec start_link({pid(), reference()}, map(), :atomics.atomics_ref()) :: pid()
  def start_link({guard, token}, plan, counters) do
    :erlang.spawn_opt(
      fn ->
        receive do
          {^token, :open, armed} ->
            collect(%{
              guard: guard,
              token: token,
              target: plan.target,
              definitions: plan.definitions,
              max_events: plan.max_events,
              counters: counters,
              armed: armed,
              recent: :queue.new(),
              batch: [],
              timer: nil,
              credits: 4
            })
        end
      end,
      [:link, message_queue_data: :on_heap, max_heap_size: @heap_limit]
    )
  end

  defp collect(%{token: token, target: target} = state) do
    receive do
      {:trace_ts, ^target, :call, {_, _, arity} = mfa, time}
      when is_integer(arity) and is_integer(time) and is_map_key(state.definitions, mfa) ->
        candidate(state, mfa, time)

      {^token, :credit} ->
        collect(%{state | credits: state.credits + 1})

      {:timeout, ref, ^token} when ref == state.timer ->
        collect(flush(%{state | timer: nil}))

      {:timeout, _, ^token} ->
        collect(state)

      {^token, :drain} ->
        finish(state, :drained)

      _ ->
        finish(state, :protocol_error)
    end
  end

  defp candidate(state, mfa, time) do
    cond do
      time < state.armed or time >= Counters.cutoff(state.counters) -> collect(state)
      state.credits == 0 -> finish(state, :sink_backpressure)
      pressured?(state.counters) -> finish(state, :mailbox_pressure)
      true -> admit(state, mfa, time)
    end
  end

  defp pressured?(counters) do
    {:message_queue_len, size} = Process.info(self(), :message_queue_len)
    Counters.sample(counters, size)
    size >= 256
  end

  defp admit(state, mfa, time) do
    recent = expire(state.recent, time - @rate_window)

    if :queue.len(recent) >= 100 do
      finish(state, :rate_limit)
    else
      seq = Counters.accept(state.counters)
      entry = %{mfa: mfa, native_time: time, trace_seq: seq}
      enqueue(%{state | recent: :queue.in(time, recent)}, entry)
    end
  end

  defp expire(queue, cutoff) do
    case :queue.peek(queue) do
      {:value, time} when time <= cutoff -> expire(:queue.drop(queue), cutoff)
      _ -> queue
    end
  end

  defp enqueue(state, entry) do
    timer = state.timer || :erlang.start_timer(20, self(), state.token)
    state = %{state | batch: [entry | state.batch], timer: timer}

    cond do
      entry.trace_seq == state.max_events -> finish(state, :event_limit)
      length(state.batch) == 16 -> collect(flush(state))
      true -> collect(state)
    end
  end

  defp flush(%{batch: []} = state), do: state

  defp flush(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    send(state.guard, {state.token, {:batch, Enum.reverse(state.batch)}})
    %{state | batch: [], timer: nil, credits: state.credits - 1}
  end

  defp finish(state, reason) do
    flush(state)
    send(state.guard, {state.token, {:finished, reason}})
  end
end
