# From app/, run once per mode in separate VMs using MIX_ENV=test mix run --no-start
# apps/goodbase_runtime/test/acceptance/history_load_helper.exs on|off
defmodule HistoryLoad do
  @moduledoc false
  alias GoodBase.Runtime.History.{Capture, Store}

  def run(enabled) do
    Application.ensure_all_started(:telemetry)
    Application.ensure_all_started(:logger)
    Application.ensure_all_started(:crypto)
    offset = :atomics.new(1, [])

    pid =
      if enabled do
        {:ok, pid} =
          Store.start_link(
            clock: fn -> System.monotonic_time(:millisecond) + :atomics.get(offset, 1) end
          )

        {:ok, _} = Capture.start_link([])
        pid
      end

    for _ <- 1..50, do: emit()
    if pid, do: Store.status()
    initial = sample(pid)
    start = System.monotonic_time(:millisecond)
    reader = if pid, do: Task.async(fn -> consume(start) end)

    windows = for second <- 1..60, do: window(pid, second, start)

    elapsed = System.monotonic_time(:millisecond) - start
    if reader, do: Task.await(reader)
    {times, samples} = Enum.unzip(windows)
    latency = times |> List.flatten() |> Enum.sort() |> Enum.at(56_999)

    peaks =
      Enum.reduce(samples, fn row, acc -> Map.merge(row, acc, fn _, a, b -> max(a, b) end) end)

    final = List.last(samples)

    recovery = if pid, do: recover(pid, final, offset)

    IO.puts(
      Jason.encode!(%{
        enabled: enabled,
        elapsed_ms: elapsed,
        p95_ns: latency,
        initial: initial,
        peaks: peaks,
        final: final,
        recovery: recovery
      })
    )
  end

  defp window(pid, second, start) do
    if pid && second == 6, do: :sys.suspend(pid)

    times =
      for tick <- 1..100 do
        due = start + (second - 1) * 1000 + tick * 10
        Process.sleep(max(0, due - System.monotonic_time(:millisecond)))
        for _ <- 1..10, do: timed_emit()
      end

    snapshot = if pid && second in [6, 7], do: stalled(pid), else: sample(pid)
    if pid && second == 7, do: :sys.resume(pid)
    {List.flatten(times), snapshot}
  end

  defp stalled(pid) do
    {slots, _, _, _} = :ets.lookup_element(Store, :ingress, 2)
    pending = :ets.select_count(slots, [{{:_, :_, :"$1", :_}, [{:"/=", :"$1", nil}], [true]}])
    true = pending <= 1024
    {:message_queue_len, queue} = Process.info(pid, :message_queue_len)
    %{pending: pending, queue: queue}
  end

  defp timed_emit do
    begin = System.monotonic_time(:nanosecond)
    emit()
    System.monotonic_time(:nanosecond) - begin
  end

  defp recover(pid, final, offset) do
    true =
      final.overwritten > 0 and final.dropped == 0 and final.evicted > 0 and final.rows == 50_000

    :atomics.put(offset, 1, 1_800_001)

    {:ok, %{"records" => []}} =
      Store.page(%{"source" => "telemetry"}, System.monotonic_time(:millisecond) + 1000)

    emit()
    %{rows: 1} = sample(pid)
  end

  defp emit do
    :telemetry.execute([:phoenix, :live_view, :mount, :stop], %{duration: 12_000}, %{})
  end

  defp consume(start) do
    Process.sleep(10_000)

    for _ <- 1..48 do
      {:ok, %{"records" => [_ | _]}} =
        Store.page(
          %{"source" => "telemetry", "limit" => 100},
          System.monotonic_time(:millisecond) + 1000
        )

      Process.sleep(1000)
    end

    System.monotonic_time(:millisecond) - start
  end

  defp sample(pid) do
    base = :erlang.memory([:total, :ets, :binary]) |> Map.new()

    if pid do
      {:message_queue_len, queue} = Process.info(pid, :message_queue_len)
      {:memory, worker} = Process.info(pid, :memory)
      {:ok, %{"sources" => [_, source]}} = Store.status()
      state = :sys.get_state(pid)
      tables = [Store, state.slots | Map.values(state.tables)]
      words = Enum.sum(for table <- tables, do: :ets.info(table, :memory))
      bytes = words * :erlang.system_info(:wordsize) + state.bytes
      rows = Enum.sum(for table <- Map.values(state.tables), do: :ets.info(table, :size))

      pending =
        :ets.select_count(state.slots, [{{:_, :_, :"$1", :_}, [{:"/=", :"$1", nil}], [true]}])

      true = rows <= 50_000 and pending <= 1024 and bytes + state.reserve <= 64 * 1024 * 1024

      Map.merge(base, %{
        queue: queue,
        owner_bytes: worker,
        rows: rows,
        pending: pending,
        retained: bytes,
        overwritten: source["overwritten"],
        dropped: source["dropped"],
        evicted: source["evicted"]
      })
    else
      base
    end
  end
end

HistoryLoad.run(System.argv() == ["on"])
