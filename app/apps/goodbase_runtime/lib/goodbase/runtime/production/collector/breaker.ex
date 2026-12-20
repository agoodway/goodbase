defmodule GoodBase.Runtime.Production.Collector.Breaker do
  @moduledoc """
  Collector-owned monotonic windows. Producers increment one of three buckets.
  For nearest-rank p99 the tail must exceed one percent to cross the boundary.
  A separate equality bucket keeps recovery strictly below the trip threshold.
  """

  @window 10_000_000_000
  @cooldown 60_000_000_000
  @threshold 100_000
  @memory_limit 32 * 1024 * 1024

  @type mode :: :closed | :open | :probe
  @type t :: %{
          required(:trips) => non_neg_integer(),
          required(:deadline) => integer(),
          optional(atom()) => term()
        }

  @doc "Starts a fresh generation at the supplied monotonic nanosecond timestamp."
  @spec new(integer()) :: t()
  def new(now) do
    %{
      mode: :closed,
      generation: make_ref(),
      deadline: now + @window,
      current: buckets(),
      next: buckets(),
      reason: nil,
      trips: 0,
      consecutive: 0,
      last_window: nil,
      memory_bytes: 0,
      shed: :counters.new(1, [:atomics])
    }
  end

  defp buckets, do: :counters.new(3, [:atomics])

  @doc "Publishes one coherent gate and two adjacent sample windows to producers."
  @spec publish(t(), :ets.tid()) :: true
  def publish(state, table) do
    :ets.insert(
      table,
      {:breaker, state.generation, state.mode, state.deadline, state.current, state.next,
       state.shed}
    )
  end

  @doc "Picks the window by start time, failing closed after a probe deadline."
  @spec enter(:ets.tid(), integer()) :: {reference(), mode(), :counters.counters_ref() | nil}
  def enter(table, now) do
    [{_, generation, mode, deadline, current, following, shed}] = :ets.lookup(table, :breaker)

    cond do
      mode == :open or (mode == :probe and now >= deadline) ->
        :counters.add(shed, 1, 1)
        {generation, :open, nil}

      now < deadline ->
        {generation, mode, current}

      now < deadline + @window ->
        {generation, mode, following}

      true ->
        {generation, mode, nil}
    end
  end

  @doc "Records a callback duration in nanoseconds without allocating a sample list."
  @spec sample(:counters.counters_ref() | nil, integer()) :: :ok
  def sample(nil, _), do: :ok
  def sample(bucket, ns) when ns < @threshold, do: :counters.add(bucket, 1, 1)
  def sample(bucket, @threshold), do: :counters.add(bucket, 2, 1)
  def sample(bucket, _), do: :counters.add(bucket, 3, 1)

  @doc "Checks memory every tick and consumes only elapsed windows, including on delayed ticks."
  @spec check(t(), integer(), non_neg_integer()) :: t()
  def check(state, now, bytes) do
    state = %{state | memory_bytes: bytes}

    cond do
      state.mode == :open and now < state.deadline -> state
      bytes >= @memory_limit -> trip(state, now, :memory)
      now < state.deadline -> state
      state.mode == :open -> restart(state, now, :probe)
      true -> finish(state, now)
    end
  end

  defp finish(state, now) do
    window = summary(state.current)
    high = window.p99 == :above
    state = %{state | last_window: window}

    cond do
      state.mode == :probe and window.p99 == :below -> restart(state, now, :closed)
      state.mode == :probe -> trip(state, now, :probe_failed)
      high and state.consecutive == 1 -> trip(state, now, :cost)
      true -> advance(state, now, high)
    end
  end

  defp summary(bucket) do
    equal = :counters.get(bucket, 2)
    above = :counters.get(bucket, 3)
    count = :counters.get(bucket, 1) + equal + above

    p99 =
      cond do
        count == 0 -> :empty
        above * 100 > count -> :above
        (above + equal) * 100 > count -> :equal
        true -> :below
      end

    %{samples: count, p99: p99}
  end

  defp advance(state, now, high) do
    state = %{
      state
      | deadline: state.deadline + @window,
        current: state.next,
        next: buckets(),
        consecutive: if(high, do: 1, else: 0)
    }

    if now >= state.deadline do
      elapsed = div(now - state.deadline, @window)
      state = finish(%{state | deadline: state.deadline + elapsed * @window}, now)
      if elapsed > 0, do: %{state | consecutive: 0}, else: state
    else
      state
    end
  end

  defp restart(state, now, mode) do
    %{
      state
      | mode: mode,
        deadline: now + @window,
        current: buckets(),
        next: buckets(),
        consecutive: 0,
        reason: nil
    }
  end

  defp trip(state, now, reason) do
    %{
      state
      | mode: :open,
        generation: make_ref(),
        reason: reason,
        deadline: now + @cooldown,
        trips: state.trips + 1,
        consecutive: 0
    }
  end

  @doc "Returns aggregate operator data without bindings, counter references or timestamps."
  @spec status(t()) :: map()
  def status(state) do
    state
    |> Map.take([:mode, :reason, :memory_bytes, :trips, :consecutive, :last_window])
    |> Map.put(:suppressed_callbacks, :counters.get(state.shed, 1))
  end
end
