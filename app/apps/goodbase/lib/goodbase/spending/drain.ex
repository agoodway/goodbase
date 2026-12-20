defmodule GoodBase.Spending.Drain do
  @moduledoc """
  Bounded maintenance loops behind the Spending cron jobs
  (`GoodBase.Spending.SweepJob`, `ReconcileJob` and `AlertJob`).

  Each run calls one public `GoodBase.Spending` function repeatedly until it
  reports no more work, a per-run cap is reached, the time budget is spent or
  a call fails. Runs do nothing while Spending is disabled. Dispatch stops do
  not apply: sweeping only releases holds or marks sends uncertain, lookups
  never send, and alerts matter most during a stop.

  Tune with `config :goodbase, GoodBase.Spending, maintenance: [...]`:

    * `:budget_ms` - wall-clock budget per run, checked between calls (30_000).
    * `:sweep` - sweep batches of up to 100 calls per run (50).
    * `:reconcile` - lookups per run (100).
    * `:alerts` - alert deliveries per run (100).

  A cap of `0` turns that task off.

  Every run emits `[:goodbase, :spending, :maintenance, :stop]` with
  measurements `%{duration: native_time, calls: n, processed: n, settled: n,
  pending: n, errors: n}` and metadata `%{task: :sweep | :reconcile | :alerts,
  result: :drained | :cap | :budget | :error | :disabled | :skipped}`. Neither
  carries ids, alert keys or error details.
  """

  require Logger

  alias GoodBase.{AdvisoryLock, Spending}
  alias GoodBase.Spending.AlertSink

  @type task :: :sweep | :reconcile | :alerts
  @type result :: :drained | :cap | :budget | :error | :disabled | :skipped

  @defaults [budget_ms: 30_000, sweep: 50, reconcile: 100, alerts: 100]
  @batch 100
  @max_reconcile_errors 10
  @sweep_lock "spending_sweep"
  @counts %{calls: 0, processed: 0, settled: 0, pending: 0, errors: 0}

  @doc """
  Runs one bounded drain of `task`. `opts` override the configured caps and
  budget. Returns the result and counts.
  """
  @spec run(task(), keyword()) :: %{result: result(), counts: map()}
  def run(task, opts \\ []) when task in [:sweep, :reconcile, :alerts] do
    started = System.monotonic_time()
    settings = settings(opts)
    cap = Keyword.fetch!(settings, task)

    {result, counts} =
      if runnable?(task, cap) do
        deadline = System.monotonic_time(:millisecond) + Keyword.fetch!(settings, :budget_ms)
        execute(task, cap, deadline)
      else
        {:disabled, @counts}
      end

    report(task, result, counts, System.monotonic_time() - started)
    %{result: result, counts: counts}
  end

  defp execute(:sweep, cap, deadline) do
    with_sweep_lock(fn -> loop(:sweep, cap, deadline, @counts, 0) end)
  end

  defp execute(task, cap, deadline), do: loop(task, cap, deadline, @counts, 0)

  defp with_sweep_lock(fun) do
    case AdvisoryLock.try_run(@sweep_lock, fun) do
      {:ok, result} -> result
      :locked -> {:skipped, @counts}
      {:error, _exception} -> {:error, @counts}
    end
  rescue
    DBConnection.ConnectionError -> {:error, @counts}
  end

  defp runnable?(:alerts, cap), do: cap > 0 and Spending.enabled?() and AlertSink.enabled?()
  defp runnable?(_task, cap), do: cap > 0 and Spending.enabled?()

  defp loop(task, cap, deadline, counts, consecutive_errors) do
    cond do
      counts.calls >= cap ->
        {:cap, counts}

      System.monotonic_time(:millisecond) >= deadline ->
        {:budget, counts}

      true ->
        {next, delta, next_errors} = step(task, consecutive_errors)
        counts = Map.merge(counts, Map.put(delta, :calls, 1), fn _k, a, b -> a + b end)

        if next == :continue,
          do: loop(task, cap, deadline, counts, next_errors),
          else: {next, counts}
    end
  end

  defp step(:sweep, _errors) do
    case Spending.sweep() do
      {:ok, n} when n >= @batch -> {:continue, %{processed: n}, 0}
      {:ok, n} -> {:drained, %{processed: n}, 0}
      _error -> {:error, %{errors: 1}, 1}
    end
  end

  defp step(:reconcile, errors) do
    case Spending.reconcile() do
      {:ok, :idle} ->
        {:drained, %{}, 0}

      {:ok, :settled} ->
        {:continue, %{processed: 1, settled: 1}, 0}

      {:ok, :pending} ->
        {:continue, %{processed: 1, pending: 1}, 0}

      {:error, :transaction} ->
        {:error, %{errors: 1}, errors + 1}

      _error ->
        next_errors = errors + 1
        next = if next_errors >= @max_reconcile_errors, do: :error, else: :continue
        {next, %{errors: 1}, next_errors}
    end
  end

  defp step(:alerts, _errors) do
    case Spending.deliver_alert() do
      {:ok, :idle} -> {:drained, %{}, 0}
      {:ok, :delivered} -> {:continue, %{processed: 1}, 0}
      _error -> {:error, %{errors: 1}, 1}
    end
  end

  defp settings(opts) do
    configured =
      case Keyword.get(Application.get_env(:goodbase, Spending, []), :maintenance, []) do
        list when is_list(list) -> list
        _other -> []
      end

    for {key, default} <- @defaults do
      value = Keyword.get(opts, key, Keyword.get(configured, key, default))
      {key, if(is_integer(value) and value >= 0, do: value, else: default)}
    end
  end

  defp report(task, result, counts, duration) do
    :telemetry.execute(
      [:goodbase, :spending, :maintenance, :stop],
      Map.put(counts, :duration, duration),
      %{task: task, result: result}
    )

    cond do
      result == :error or counts.errors > 0 ->
        Logger.warning(
          "spending #{task} result=#{result} calls=#{counts.calls} " <>
            "processed=#{counts.processed} settled=#{counts.settled} " <>
            "pending=#{counts.pending} errors=#{counts.errors}"
        )

      counts.processed > 0 or result in [:cap, :budget] ->
        Logger.info(
          "spending #{task} result=#{result} calls=#{counts.calls} " <>
            "processed=#{counts.processed} settled=#{counts.settled} pending=#{counts.pending}"
        )

      true ->
        :ok
    end
  end
end
