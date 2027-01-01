defmodule GoodBase.Observability.Writer do
  @moduledoc """
  Drains the collector oldest first, retaining one immutable measurement until
  acknowledgement. At capacity only a bounded loss write may bypass it.
  After three transient failures each backoff admits only one half-open probe.
  """
  use GenServer, shutdown: 2_000

  alias GoodBase.Observability.{Batch, Collector}

  @minute 60_000
  @backoff [1_000, 2_000, 4_000, 8_000, 16_000, 30_000]

  @doc "Starts the node-local writer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Reports writer health without exposing the pending batch or exception details."
  @spec status() :: map()
  def status, do: GenServer.call(__MODULE__, :status)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      checkout: Keyword.get(opts, :checkout, &Collector.checkout/1),
      persist: Keyword.get(opts, :persist, &Batch.persist/1),
      jitter: Keyword.get(opts, :jitter, fn max -> :rand.uniform(max + 1) - 1 end),
      schedule: Keyword.get(opts, :schedule, &Process.send_after/3),
      task: nil,
      pending: nil,
      receipt: nil,
      blocked: nil,
      stopping: false,
      circuit: :closed,
      last_error: nil,
      failures: 0
    }

    {:ok, next_minute(state)}
  end

  @impl true
  def handle_call(:status, _, state) do
    status = %{
      circuit: state.circuit,
      last_error: state.last_error,
      in_flight: not is_nil(state.task),
      pending: not is_nil(state.pending)
    }

    {:reply, status, state}
  end

  @impl true
  def handle_info(:flush, %{task: nil} = state) do
    circuit = if state.circuit == :open, do: :half_open, else: :closed
    {:noreply, attempt(%{state | circuit: circuit})}
  end

  def handle_info(:flush, state), do: {:noreply, state}

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(%{state | task: nil}, result)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: %Task{ref: ref}} = state) do
    {:noreply, retry(%{state | task: nil}, :unavailable)}
  end

  def handle_info({:EXIT, _, _}, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) when reason in [:normal, :shutdown] do
    deadline = System.monotonic_time(:millisecond) + 1_900
    state = %{state | stopping: true}
    drain(if(state.task, do: state, else: attempt(state)), deadline)
  end

  def terminate(_, _), do: :ok

  defp drain(%{task: nil}, _), do: :ok

  defp drain(%{task: task} = state, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    case Task.yield(task, remaining) do
      {:ok, result} when remaining > 0 -> drain(finish(%{state | task: nil}, result), deadline)
      nil -> Task.shutdown(task, :brutal_kill)
      _ -> :ok
    end
  end

  defp attempt(%{pending: nil} = state),
    do: checkout(state, if(state.stopping, do: :shutdown, else: :normal))

  defp attempt(%{pending: batch, persist: persist} = state) do
    %{state | task: async(fn -> persist.(batch) end)}
  end

  defp checkout(%{checkout: fun} = state, mode) do
    %{state | task: async(fn -> {:checkout, mode, fun.(mode)} end)}
  end

  defp async(fun) do
    Task.async(fn ->
      try do
        fun.()
      catch
        _, _ -> {:error, :unavailable}
      end
    end)
  end

  defp finish(state, {:checkout, :gaps, :empty}), do: retry(state, :capacity)
  defp finish(state, {:checkout, :shutdown, :empty}), do: state
  defp finish(%{stopping: true} = state, {:checkout, :normal, :empty}), do: attempt(state)

  defp finish(state, {:checkout, :normal, :empty}),
    do: next_minute(%{state | failures: 0, circuit: :closed})

  defp finish(state, {:checkout, :gaps, {:ok, batch, _}}),
    do: attempt(%{state | blocked: state.pending, pending: batch, receipt: batch.batch_id})

  defp finish(state, {:checkout, _, {:ok, batch, _}}),
    do: attempt(%{state | pending: batch, receipt: batch.batch_id})

  defp finish(state, :ok), do: acknowledge(state, nil)
  defp finish(state, {:error, :duplicate_collector}), do: acknowledge(state, :duplicate_collector)
  defp finish(state, {:acknowledged, reason}), do: retire(state, reason)

  defp finish(state, {:error, reason}) when reason in [:conflict, :expired] do
    reject(state, state.pending, reason)
  end

  defp finish(%{pending: batch} = state, {:error, :capacity}) do
    if batch[:gaps_only], do: retry(state, :capacity), else: checkout(state, :gaps)
  end

  defp finish(state, {:error, reason}), do: retry(state, reason)

  # Order the next checkout after ack without blocking the writer on a stalled
  # collector. A replacement loss envelope still releases the original receipt.
  defp acknowledge(%{receipt: receipt} = state, reason) do
    task =
      async(fn ->
        :ok = Collector.ack(receipt)
        {:acknowledged, reason}
      end)

    %{state | task: task}
  end

  defp retire(%{blocked: batch} = state, _) when not is_nil(batch) do
    state = %{state | blocked: nil, pending: batch, receipt: batch.batch_id}
    if state.stopping, do: attempt(state), else: retry(state, :capacity)
  end

  defp retire(state, reason) do
    attempt(%{
      state
      | pending: nil,
        receipt: nil,
        circuit: :closed,
        failures: 0,
        last_error: reason
    })
  end

  defp reject(state, %{gaps_only: true} = batch, reason) do
    # Refresh an expired envelope, but keep the original identity and reservation.
    retry(%{state | pending: loss_batch(batch, batch.gaps)}, reason)
  end

  defp reject(state, batch, reason) do
    case rejected_gaps(reason, batch) do
      [] -> acknowledge(state, reason)
      gaps -> attempt(%{state | pending: loss_batch(batch, gaps), last_error: reason})
    end
  end

  defp rejected_gaps(:conflict, batch) do
    bounded([{batch.minute, DateTime.add(batch.minute, 60)} | batch.gaps])
  end

  defp rejected_gaps(_, batch), do: batch.gaps

  defp bounded(gaps) when length(gaps) <= 32, do: gaps

  defp bounded(gaps) do
    {oldest, rest} = gaps |> Enum.sort_by(&elem(&1, 0), DateTime) |> Enum.split(-31)
    {first, _} = hd(oldest)
    last = Enum.max_by(oldest, &elem(&1, 1), DateTime) |> elem(1)
    [{first, last} | rest]
  end

  defp loss_batch(batch, gaps) do
    minute = DateTime.from_unix!((div(System.system_time(:second), 60) - 1) * 60)

    batch
    |> Map.delete(:shutdown)
    |> Map.merge(%{
      minute: minute,
      rows: [],
      coverage: :partial,
      gaps_only: true,
      gaps: gaps,
      batch_id: Ecto.UUID.generate()
    })
  end

  defp retry(%{stopping: true} = state, _), do: state

  defp retry(state, reason) do
    delay = Enum.at(@backoff, state.failures)
    failures = min(state.failures + 1, length(@backoff) - 1)
    circuit = if failures >= 3, do: :open, else: :closed
    state.schedule.(self(), :flush, delay - state.jitter.(div(delay, 5)))
    %{state | failures: failures, circuit: circuit, last_error: reason}
  end

  defp next_minute(state) do
    delay = @minute - rem(System.system_time(:millisecond), @minute)
    state.schedule.(self(), :flush, delay + state.jitter.(10_000))
    state
  end
end
