defmodule GoodBase.IntervalWorker do
  @moduledoc """
  Runs a zero-arity function on an in-process timer.

  The first run is one interval after start, and each interval gets up to 10%
  added at random so nodes started together drift apart. A run that raises,
  throws or exits is logged as `"<label> run failed"`, without the reason, and
  the timer keeps going.
  """
  use GenServer

  require Logger

  @default_interval_ms :timer.hours(1)

  @doc """
  Starts the worker.

  ## Options

    * `:name` - the registered name (required)
    * `:run` - the zero-arity function to call each interval (required)
    * `:label` - names the worker in its failure log (required)
    * `:interval_ms` - time between runs (default one hour)
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    state = %{
      run: Keyword.fetch!(opts, :run),
      label: Keyword.fetch!(opts, :label),
      interval_ms: Keyword.get(opts, :interval_ms, @default_interval_ms)
    }

    schedule(state.interval_ms)
    {:ok, state}
  end

  @impl true
  def handle_info(:run, state) do
    run_safely(state)
    schedule(state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A failed run must not take the process down; the next interval retries.
  defp run_safely(%{run: run, label: label}) do
    run.()
  rescue
    _error -> Logger.error("#{label} run failed")
  catch
    _kind, _reason -> Logger.error("#{label} run failed")
  end

  defp schedule(interval_ms) do
    jitter = :rand.uniform(max(div(interval_ms, 10), 1)) - 1
    Process.send_after(self(), :run, interval_ms + jitter)
  end
end
