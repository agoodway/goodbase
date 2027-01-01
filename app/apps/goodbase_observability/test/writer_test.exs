defmodule GoodBase.Observability.WriterTest do
  use ExUnit.Case, async: false

  alias GoodBase.Observability.{Batch, Collector, Writer}

  @minute ~U[2026-12-21 12:00:00Z]
  @next DateTime.add(@minute, 60)
  @gap {DateTime.add(@minute, -120), DateTime.add(@minute, -60)}
  @snapshot %{
    minute: @minute,
    collector_id: "first",
    build_id: "build",
    coverage: :complete,
    rows: [:row]
  }

  setup context do
    parent = self()

    opts = [
      persist: fn batch -> ask(parent, {:persist, batch}) end,
      jitter: fn max -> if max == 10_000, do: max, else: 0 end,
      schedule: fn pid, msg, delay -> send(parent, {:timer, pid, msg, delay}) end
    ]

    if context[:collector] do
      time = :atomics.new(1, [])
      now = fn -> DateTime.to_unix(@minute) + :atomics.get(time, 1) end
      collector = {Collector, clock: now, monotonic: now}
      start_supervised!(collector)
      %{time: time, collector: collector, opts: opts}
    else
      checkout = fn
        :shutdown -> :empty
        :normal -> ask(parent, :checkout)
      end

      pid = start_supervised!({Writer, [checkout: checkout] ++ opts})
      assert_receive {:timer, ^pid, msg, delay}
      assert delay in 10_001..70_000
      send(pid, msg)
      :ok
    end
  end

  test "lost acknowledgement backs off to one probe, without rebuilding or taking another minute" do
    checkout({:ok, @snapshot, [@gap]})
    assert_receive {{:persist, batch}, worker}
    Process.exit(worker, :kill)

    for {delay, index} <- Enum.with_index([1, 2, 4, 8, 16, 30, 30]) do
      assert_receive {:timer, pid, msg, milliseconds}
      assert milliseconds == delay * 1_000
      assert Writer.status().circuit == if(index >= 2, do: :open, else: :closed)
      send(pid, msg)
      assert_receive {{:persist, ^batch}, probe}
      send(pid, msg)

      assert Writer.status() == %{
               circuit: if(index >= 2, do: :half_open, else: :closed),
               last_error: :unavailable,
               pending: true,
               in_flight: true
             }

      refute_received {:checkout, _}
      refute_received {{:persist, _}, _}
      send(probe, if(index == 6, do: :ok, else: {:error, :unavailable}))
    end

    checkout({:ok, %{@snapshot | minute: @next}, []})
    assert_receive {{:persist, %{minute: @next, gaps: []}}, worker}
    assert %{last_error: nil, circuit: :closed} = Writer.status()
    send(worker, :ok)
    checkout(:empty)
    assert_receive {:timer, _, _, _}
  end

  test "conflict retires the batch but confirms its invalidation and independent loss together" do
    checkout({:ok, @snapshot, [@gap]})
    assert_receive {{:persist, original}, worker}
    send(worker, {:error, :conflict})
    assert_receive {{:persist, loss}, worker}
    assert loss.batch_id != original.batch_id
    assert %{collector_id: "first", coverage: :partial, gaps_only: true, rows: []} = loss
    assert @gap in loss.gaps
    assert {@minute, @next} in loss.gaps
    send(worker, {:error, :busy})
    assert_receive {:timer, pid, msg, 1_000}
    send(pid, msg)
    assert_receive {{:persist, ^loss}, worker}
    send(worker, :ok)
    checkout(:empty)
    assert_receive {:timer, _, _, _}
  end

  @tag :collector
  test "expired loss retries independently across collector restart", %{
    collector: collector,
    opts: opts,
    time: time
  } do
    for _ <- 1..6, do: tick(time)
    pid = start_supervised!({Writer, opts})
    assert_receive {:timer, ^pid, msg, _}
    send(pid, msg)
    assert_receive {{:persist, %{collector_id: id, gaps: [gap]}}, worker}
    send(worker, {:error, :expired})
    assert_receive {{:persist, %{gaps_only: true, gaps: [^gap]}}, worker}
    stop_supervised!(Collector)
    start_supervised!(collector)
    tick(time)
    {:ok, replacement, []} = Collector.checkout()
    send(worker, {:error, :expired})
    assert_receive {:timer, ^pid, ^msg, 1_000}
    refute_received {{:persist, _}, _}
    send(pid, msg)
    assert_receive {{:persist, %{collector_id: ^id, gaps_only: true, gaps: [^gap]}}, worker}
    send(worker, :ok)
    assert_receive {{:persist, ^replacement}, worker}
    send(worker, :ok)
    assert_receive {:timer, _, _, _}
  end

  @tag :collector
  test "capacity probes persist refreshed late gaps without changing the blocked batch", %{
    opts: opts,
    time: time
  } do
    tick(time)
    pid = start_supervised!({Writer, opts})
    assert_receive {:timer, ^pid, msg, _}
    send(pid, msg)
    assert_receive {{:persist, batch}, worker}
    send(worker, {:error, :capacity})
    assert_receive {:timer, ^pid, ^msg, 1_000}
    for _ <- 1..6, do: tick(time)
    send(pid, msg)
    assert_receive {{:persist, ^batch}, worker}
    send(worker, {:error, :capacity})
    assert_receive {{:persist, %{gaps_only: true, gaps: [gap]} = loss}, worker}
    assert loss.collector_id == batch.collector_id
    send(worker, {:error, :expired})
    assert_receive {:timer, ^pid, ^msg, 2_000}
    send(pid, msg)
    assert_receive {{:persist, %{gaps: [^gap]} = refreshed}, worker}
    assert refreshed.batch_id != loss.batch_id
    send(worker, :ok)
    assert_receive {:timer, ^pid, ^msg, 4_000}
    assert :empty = Collector.checkout(:gaps)
    assert {:ok, ^batch, []} = Collector.checkout()
    send(pid, msg)
    assert_receive {{:persist, ^batch}, worker}
    send(worker, :ok)

    for _ <- 1..5 do
      assert_receive {{:persist, %{gaps: []}}, worker}
      send(worker, :ok)
    end

    assert_receive {:timer, _, _, _}
  end

  @tag :collector
  test "shutdown retries pending backoff then drains sealed and current once", %{
    opts: opts,
    time: time
  } do
    parent = self()

    persist = fn batch ->
      send(parent, {:write, batch})
      if :atomics.get(time, 1) == 60, do: {:error, :busy}, else: :ok
    end

    tick(time)
    pid = start_supervised!({Writer, Keyword.put(opts, :persist, persist)})
    assert_receive {:timer, ^pid, msg, _}
    send(pid, msg)
    assert_receive {:write, original}
    assert_receive {:timer, ^pid, ^msg, 1_000}
    tick(time)
    invite()
    stop_supervised!(Writer)
    assert_received {:write, ^original}
    assert_received {:write, %{minute: @next, coverage: :complete}}
    assert_received {:write, %{shutdown: true, coverage: :partial, rows: [%{count: 1}]}}
    refute_received {:write, _}
    assert :empty = Collector.checkout()
  end

  @tag :collector
  test "shutdown during jitter and writer restart keep subsequent minutes live", %{
    opts: opts,
    time: time
  } do
    parent = self()

    persist = fn batch ->
      send(parent, {:write, batch})
      :ok
    end

    writer = {Writer, Keyword.put(opts, :persist, persist)}
    start_supervised!(writer)
    invite()
    stop_supervised!(Writer)

    assert_received {:write,
                     %{minute: @minute, shutdown: true, coverage: :partial, rows: [%{count: 1}]}}

    assert :empty = Collector.checkout(:shutdown)
    pid = start_supervised!(writer)
    tick(time)
    invite()
    tick(time)
    send(pid, :flush)
    assert_receive {:write, %{minute: @next, rows: [%{count: 1}]}}
    stop_supervised!(Writer)
    assert_received {:write, %{shutdown: true, rows: []}}
    refute_received {:write, _}
  end

  test "shutdown cancels a stalled write within the child deadline" do
    checkout({:ok, @snapshot, []})
    assert_receive {{:persist, _}, worker}
    ref = Process.monitor(worker)
    assert %{shutdown: 2_000} = Writer.child_spec([])
    stop_supervised!(Writer)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}
  end

  test "duplicate identity is terminal and its gaps do not migrate to a restarted collector" do
    checkout({:ok, @snapshot, [@gap]})
    assert_receive {{:persist, _}, worker}
    send(worker, {:error, :duplicate_collector})
    checkout(:noproc)
    assert_receive {:timer, pid, msg, 1_000}
    send(pid, msg)
    checkout({:ok, %{@snapshot | collector_id: "second"}, []})
    assert_receive {{:persist, %{collector_id: "second", gaps: []}}, worker}
    send(worker, :ok)
    checkout(:empty)
    assert_receive {:timer, _, _, _}
  end

  defp tick(time) do
    :atomics.add(time, 1, 60)
    Collector.tick()
  end

  defp invite do
    GoodBase.Instrumentation.operation(nil, "members.invite", fn -> :ok end)
  end

  defp checkout({:ok, snapshot, gaps}) do
    assert_receive {:checkout, worker}
    send(worker, {:ok, Batch.new(snapshot, gaps), gaps})
  end

  defp checkout(result) do
    assert_receive {:checkout, worker}
    send(worker, result)
  end

  defp ask(parent, request) do
    ref = Process.monitor(parent)
    send(parent, {request, self()})

    receive do
      {:DOWN, ^ref, :process, _, _} -> exit(:noproc)
      :noproc -> exit(:noproc)
      result -> result
    end
  end
end
