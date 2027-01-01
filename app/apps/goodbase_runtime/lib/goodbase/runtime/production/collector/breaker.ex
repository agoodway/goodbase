defmodule GoodBase.Runtime.Production.Collector.Breaker do
  @moduledoc """
  Collector-owned monotonic windows of tracked callbacks (roots). A root's
  terminal handler records the Runtime handler time it spent across all of its
  events into the window its terminal entered. A window is above the limit when
  at least three of its roots, and more than one percent of them, spent more
  than `limit_ns/0`. Two
  consecutive closed windows above the limit trip the breaker, and a probe
  closes it only with a recorded window that is not above. Events outside a
  tracked callback never reach a window.
  """

  @window 10_000_000_000
  @cooldown 60_000_000_000
  # The single per-root limit. Recalibrate from the Runtime handler baseline.
  @limit 2_000_000
  # At a few saves per second one slow save is already over 1% of a window.
  @min_over 3
  @memory_limit 32 * 1024 * 1024
  # Counter slots of one window bucket.
  @roots 1
  @over 2
  @runtime_ns 3

  @type mode :: :closed | :open | :probe
  @typedoc """
  The roots one window recorded. :roots counts terminals, :roots_over_limit
  those whose Runtime handler time exceeded `limit_ns/0`, and :runtime_ns sums
  every recorded root's time. :verdict is :above when roots_over_limit >= 3 and
  roots_over_limit * 100 > roots.
  """
  @type summary :: %{
          roots: non_neg_integer(),
          roots_over_limit: non_neg_integer(),
          runtime_ns: non_neg_integer(),
          verdict: :empty | :below | :above
        }
  @typedoc """
  One finished window and the decision it caused. :deadline_ns is the monotonic
  end of the recorded bucket and :mode is the mode before the decision. Skipped
  windows have no entry, so they appear only as a gap between deadlines.
  """
  @type window :: %{
          mode: :closed | :probe,
          deadline_ns: integer(),
          roots: non_neg_integer(),
          roots_over_limit: non_neg_integer(),
          runtime_ns: non_neg_integer(),
          verdict: :empty | :below | :above,
          decision: :advance | :cost | :probe_failed | :recovered,
          consecutive: 0..2
        }
  @typedoc """
  Operator data without bindings, counter references or timestamps. :limit_ns
  is the per-root limit the windows were judged against.
  """
  @type status :: %{
          mode: mode(),
          reason: nil | :cost | :memory | :probe_failed,
          memory_bytes: non_neg_integer(),
          trips: non_neg_integer(),
          consecutive: 0..1,
          limit_ns: pos_integer(),
          last_window: summary() | nil,
          suppressed_callbacks: non_neg_integer(),
          suppressed_events: non_neg_integer()
        }
  @type t :: %{
          required(:trips) => non_neg_integer(),
          required(:deadline) => integer(),
          required(:windows) => [window()],
          optional(atom()) => term()
        }

  @doc "Runtime handler nanoseconds one root may spend before it counts against the window."
  @spec limit_ns() :: pos_integer()
  def limit_ns, do: @limit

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
      windows: [],
      memory_bytes: 0,
      shed: :counters.new(1, [:atomics])
    }
  end

  defp buckets, do: :counters.new(3, [:atomics])

  @doc "Publishes one coherent gate and two adjacent windows to producers."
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

  @doc """
  Records one root's total Runtime handler time in nanoseconds. Only a tracked
  callback's terminal handler calls this, once per root.
  """
  @spec record(:counters.counters_ref() | nil, integer()) :: :ok
  def record(nil, _), do: :ok

  def record(bucket, ns) do
    :counters.add(bucket, @roots, 1)
    :counters.add(bucket, @runtime_ns, ns)
    if ns > @limit, do: :counters.add(bucket, @over, 1), else: :ok
  end

  @doc """
  Checks memory every tick and consumes only elapsed windows, including on delayed ticks.
  :windows holds the decisions of this check alone, oldest first and at most two.
  """
  @spec check(t(), integer(), non_neg_integer()) :: t()
  def check(state, now, bytes) do
    state = %{state | memory_bytes: bytes, windows: []}

    cond do
      state.mode == :open and now < state.deadline -> state
      bytes >= @memory_limit -> trip(state, now, :memory)
      now < state.deadline -> state
      state.mode == :open -> restart(state, now, :probe)
      true -> finish(state, now, state.deadline)
    end
  end

  defp finish(state, now, ended) do
    window = summary(state.current)
    high = window.verdict == :above

    decision = decision(state.mode, window.verdict, state.consecutive)

    entry =
      Map.merge(window, %{
        mode: state.mode,
        deadline_ns: ended,
        decision: decision,
        consecutive: if(high, do: state.consecutive + 1, else: 0)
      })

    state = %{state | last_window: window, windows: state.windows ++ [entry]}

    case decision do
      :advance -> advance(state, now, high)
      :recovered -> restart(state, now, :closed)
      reason -> trip(state, now, reason)
    end
  end

  defp decision(:probe, :below, _), do: :recovered
  defp decision(:probe, _, _), do: :probe_failed
  defp decision(:closed, :above, 1), do: :cost
  defp decision(:closed, _, _), do: :advance

  defp summary(bucket) do
    [roots, over, runtime_ns] =
      for slot <- [@roots, @over, @runtime_ns], do: :counters.get(bucket, slot)

    verdict =
      cond do
        roots == 0 -> :empty
        over >= @min_over and over * 100 > roots -> :above
        true -> :below
      end

    %{roots: roots, roots_over_limit: over, runtime_ns: runtime_ns, verdict: verdict}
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
      # The bucket was sampled until this deadline, before any skipped windows.
      ended = state.deadline
      state = finish(%{state | deadline: ended + elapsed * @window}, now, ended)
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

  @doc """
  Returns aggregate operator data without bindings, counter references or timestamps.
  Suppression counts telemetry events, so one callback can add several. The
  :suppressed_callbacks key is the original name for :suppressed_events.
  """
  @spec status(t()) :: status()
  def status(state) do
    suppressed = :counters.get(state.shed, 1)

    state
    |> Map.take([:mode, :reason, :memory_bytes, :trips, :consecutive, :last_window])
    |> Map.merge(%{
      limit_ns: @limit,
      suppressed_callbacks: suppressed,
      suppressed_events: suppressed
    })
  end
end
