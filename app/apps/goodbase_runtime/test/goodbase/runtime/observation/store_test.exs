defmodule GoodBase.Runtime.Observation.StoreTest do
  use ExUnit.Case, async: false

  alias GoodBase.Runtime.Observation.{Event, Store}
  alias GoodBase.Runtime.Observation.Store.TraceSink

  @behaviour TraceSink
  @fixtures Path.expand("../../../fixtures/events", __DIR__)
  @labels %{{"db.query", "repo"} => MapSet.new(["GoodBase.Repo"])}

  defp fixture(name), do: Path.join(@fixtures, name <> ".json") |> File.read!() |> Jason.decode!()

  defp start_store(opts \\ []) do
    clock = :atomics.new(1, [])
    pid = start_supervised!({Store, Keyword.put(opts, :clock, fn -> :atomics.get(clock, 1) end)})
    {:ok, handle} = Store.ingress()
    %{writer: pid, handle: handle, clock: clock, row: query(handle.epoch)}
  end

  defp query(epoch) do
    payload = Enum.find(fixture("save")["events"], &(&1["attrs"]["operation"] == "SELECT"))

    {:ok, row} =
      Event.stage(epoch, Map.delete(payload, "seq"), @labels, {:epoch_hmac, <<42::256>>})

    row
  end

  defp trace(epoch) do
    trace = fixture("private")["trace"]

    header = %{
      trace_id: trace["trace_id"],
      process_id: trace["process_id"],
      definitions: trace["definitions"]
    }

    {:ok, row} = Event.trace(epoch, Map.delete(trace["point"], "seq"), header)
    row
  end

  defp stage(ctx, n) do
    payload = Map.put(ctx.row.payload, "emitter_seq", Integer.to_string(n))
    {:ok, row} = Event.stage(ctx.handle.epoch, payload, @labels, {:epoch_hmac, ctx.row.equality})
    assert :ok = Store.stage(ctx.handle, row)
  end

  defp scan(ctx, lower, upper, limit \\ 2000) do
    Store.scan(%{epoch: ctx.handle.epoch, after_seq: lower, through_seq: upper, limit: limit})
  end

  defp paused(ctx, fun) do
    :sys.suspend(ctx.writer)

    try do
      fun.()
    after
      :sys.resume(ctx.writer)
    end
  end

  defp await_count(n) do
    eventually(fn -> match?(%{latest_seq: ^n, pending: 0}, Store.checkpoint()) end)
    Store.checkpoint()
  end

  defp eventually(fun, attempts \\ 500)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, attempts) do
    if fun.() do
      :ok
    else
      receive do
      after
        2 -> eventually(fun, attempts - 1)
      end
    end
  end

  test "disabled before boot, fresh epoch and clock anchors on every restart" do
    assert {:error, :disabled} = Store.ingress()
    pid = start_supervised!(Store)
    assert {:ok, handle} = Store.ingress()
    assert %DateTime{time_zone: "Etc/UTC"} = handle.anchor_utc

    assert Store.checkpoint().mono_us <=
             System.convert_time_unit(
               System.monotonic_time() - handle.origin_native,
               :native,
               :microsecond
             )

    row = query(handle.epoch)
    assert :ok = Store.stage(handle, row)
    await_count(1)
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    eventually(fn -> match?({:ok, _}, Store.ingress()) end)
    {:ok, fresh} = Store.ingress()
    refute fresh.epoch == handle.epoch
    assert {:error, :recorder_restarted} = Store.stage(handle, row)
    assert {:error, :recorder_restarted} = Store.stage(fresh, row)
    assert {:error, :recorder_restarted} = Store.record_loss(handle, :lv, :projection)
    assert {:error, :recorder_restarted} = scan(%{handle: handle}, 0, 1)
    assert %{latest_seq: 0, pending: 0, losses: losses} = Store.checkpoint()
    assert losses == %{}
  end

  test "concurrent emitters finish under suspension, draining only the bounded visible tickets" do
    ctx = start_store()

    paused(ctx, fn ->
      results =
        1..8
        |> Task.async_stream(
          fn _ ->
            Enum.frequencies(for _ <- 1..1000, do: Store.stage(ctx.handle, ctx.row))
          end,
          max_concurrency: 8
        )
        |> Enum.reduce(%{}, fn {:ok, result}, totals ->
          Map.merge(totals, result, fn _, a, b -> a + b end)
        end)

      assert results == %{:ok => 512, {:error, :ingress_busy} => 7488}
      assert {:message_queue_len, count} = Process.info(ctx.writer, :message_queue_len)
      assert count <= 1
    end)

    assert %{losses: %{{:db, :ingress_busy} => 7488}} = await_count(512)
    assert {:ok, %{rows: rows}} = scan(ctx, 0, 512)
    assert Enum.map(rows, & &1.payload["seq"]) == Enum.map(1..512, &Integer.to_string/1)
  end

  test "eight probes even with spare capacity, slot wrap and exact counter families" do
    ctx = start_store(capacity: 16)

    paused(ctx, fn ->
      Enum.each(1..8, &stage(ctx, &1))
      :atomics.put(ctx.handle.ticket, 1, 16)
      assert {:error, :ingress_busy} = Store.stage(ctx.handle, ctx.row)
      stage(ctx, 9)

      for {family, cause} <- [lv: :projection, job: :mapping_lost, all: :handler_down] do
        assert :ok = Store.record_loss(ctx.handle, family, cause)
      end
    end)

    cp = await_count(9)

    assert cp.losses == %{
             {:db, :ingress_busy} => 1,
             {:lv, :projection} => 1,
             {:job, :mapping_lost} => 1,
             {:all, :handler_down} => 1
           }

    assert {:ok, %{rows: rows}} = scan(ctx, 0, 9)
    assert Enum.map(rows, & &1.payload["emitter_seq"]) == Enum.map(1..9, &Integer.to_string/1)
  end

  test "retention uses exact committed JSON plus private bytes and commit age" do
    row = query(fixture("save")["epoch"])
    {:ok, committed} = Event.commit(row, row.epoch, 1)
    charge = byte_size(Jason.encode!(committed.payload)) + 32
    ctx = start_store(max_bytes: 2 * charge, max_age_us: 100)
    :atomics.put(ctx.clock, 1, 10)
    stage(ctx, 1)
    stage(ctx, 2)
    assert %{evicted_through: 0, bytes: bytes, oldest_us: 10} = await_count(2)
    assert bytes == 2 * charge
    :atomics.put(ctx.clock, 1, 15)
    stage(ctx, 3)
    assert %{evicted_through: 1} = await_count(3)
    :atomics.put(ctx.clock, 1, 110)
    assert {:ok, %{evicted_through: 2, rows: [last]}} = scan(ctx, 0, 3)
    assert last.payload["seq"] == "3"
    assert last.equality == row.equality
    :atomics.put(ctx.clock, 1, 115)
    assert %{oldest_us: nil, latest_seq: 3, evicted_through: 3, bytes: 0} = Store.checkpoint()
    assert {:ok, %{rows: [], examined_through: 3}} = scan(ctx, 0, 3)
  end

  test "paging is numeric, replayable, bounded, and reports eviction between pages" do
    ctx = start_store(max_count: 4)
    assert {:ok, %{rows: [], examined_through: 0}} = scan(ctx, 0, 0)
    Enum.each(1..12, &stage(ctx, &1))
    await_count(12)

    assert {:ok, %{rows: rows, examined_through: 10, evicted_through: 8} = first} =
             scan(ctx, 0, 12, 2)

    assert Enum.map(rows, & &1.payload["seq"]) == ["9", "10"]
    assert {:ok, ^first} = scan(ctx, 0, 12, 2)
    assert {:error, :invalid_limit} = scan(ctx, 0, 12, 2001)
    Enum.each(13..15, &stage(ctx, &1))
    await_count(15)
    assert {:ok, %{rows: [last], examined_through: 12, evicted_through: 11}} = scan(ctx, 10, 12)
    assert last.payload["seq"] == "12"
  end

  test "idle CUT recovers strict TTL and grace even after all boundary rows were evicted" do
    ctx = start_store(max_count: 1)
    assert {:ok, %{latest_seq: 0, mono_us: 0}, ref} = Store.schedule(ctx.handle.epoch, 100, 20)
    assert {:error, :not_due} = Store.checkpoint_at(100)

    for {time, n} <- Enum.with_index([99, 100, 100, 119, 120, 121, 130], 1) do
      :atomics.put(ctx.clock, 1, time)
      stage(ctx, n)
      await_count(n)
    end

    assert %{latest_seq: 1, mono_us: 100} = stop = Store.checkpoint_at(100)
    assert {:ok, ^stop} = Store.close(ref)
    assert %{latest_seq: 4, mono_us: 120} = final = Store.checkpoint_at(120)
    Store.record_loss(ctx.handle, :lv, :context_lost)
    assert ^final = Store.checkpoint_at(120)
    assert :ok = Store.cancel(ref)
    assert {:error, :checkpoint_lost} = Store.checkpoint_at(100)
    assert %{latest_seq: 6} = Store.checkpoint_at(130)
  end

  test "explicit close wins once and replaces the scheduled seal, including zero grace" do
    ctx = start_store()
    {:ok, _, ref} = Store.schedule(ctx.handle.epoch, 100, 10)
    {:ok, _, zero} = Store.schedule(ctx.handle.epoch, 100, 0)
    :atomics.put(ctx.clock, 1, 40)
    stage(ctx, 1)
    await_count(1)
    assert {:ok, %{mono_us: 40, latest_seq: 1} = stop} = Store.close(ref)
    assert {:ok, ^stop} = Store.close(zero)
    stage(ctx, 2)
    await_count(2)
    :atomics.put(ctx.clock, 1, 50)
    stage(ctx, 3)
    await_count(3)
    assert {:ok, ^stop} = Store.close(zero)
    assert {:ok, ^stop} = Store.close(ref)
    assert %{latest_seq: 2} = Store.checkpoint_at(50)
    assert %{latest_seq: 0} = Store.checkpoint_at(40)
  end

  test "overlapping deadlines sweep age chronologically and distinguish manual stops at the same time" do
    ctx = start_store(max_age_us: 15)
    {:ok, _, _} = Store.schedule(ctx.handle.epoch, 10, 10)
    {:ok, _, _} = Store.schedule(ctx.handle.epoch, 12, 8)
    {:ok, _, manual} = Store.schedule(ctx.handle.epoch, 50, 0)
    stage(ctx, 1)
    await_count(1)
    :atomics.put(ctx.clock, 1, 20)
    stage(ctx, 2)
    await_count(2)
    assert {:ok, %{latest_seq: 2}} = Store.close(manual)
    assert %{latest_seq: 1, evicted_through: 0} = Store.checkpoint_at(10)
    assert %{latest_seq: 1, evicted_through: 0} = Store.checkpoint_at(12)
    assert %{latest_seq: 1, evicted_through: 1} = Store.checkpoint_at(20)
  end

  test "a single drain batch can cross both close and seal" do
    armed = :atomics.new(1, [])

    clock = fn ->
      {:ok, handle} = Store.ingress()
      :atomics.get(armed, 1) * (4 - :ets.info(handle.slots, :size))
    end

    writer = start_supervised!({Store, clock: clock})
    {:ok, handle} = Store.ingress()
    row = query(handle.epoch)
    {:ok, _, _} = Store.schedule(handle.epoch, 1, 2)

    paused(%{writer: writer}, fn ->
      for _ <- 1..4, do: assert(:ok = Store.stage(handle, row))
      :atomics.put(armed, 1, 1)
    end)

    await_count(4)
    assert %{latest_seq: 1, pending: 3} = Store.checkpoint_at(1)
    assert %{latest_seq: 3, pending: 1} = Store.checkpoint_at(3)
  end

  test "deadline checked before taking a pending slot while writer is suspended" do
    ctx = start_store()
    {:ok, _, ref} = Store.schedule(ctx.handle.epoch, 100, 0)

    paused(ctx, fn ->
      stage(ctx, 1)
      Store.record_loss(ctx.handle, :domain, :projection)
      :atomics.put(ctx.clock, 1, 120)
    end)

    await_count(1)

    assert %{pending: 1, latest_seq: 0, mono_us: 100, losses: %{{:domain, :projection} => 1}} =
             cp = Store.checkpoint_at(100)

    assert {:ok, ^cp} = Store.close(ref)
  end

  test "bounded schedules release on cancellation and sweep abandoned handles" do
    ctx = start_store()

    refs =
      for _ <- 1..64 do
        {:ok, _, ref} = Store.schedule(ctx.handle.epoch, 100, 0)
        ref
      end

    assert {:error, :capacity} = Store.schedule(ctx.handle.epoch, 100, 0)
    Store.cancel(hd(refs))
    assert {:ok, _, _} = Store.schedule(ctx.handle.epoch, 100, 0)
    :atomics.put(ctx.clock, 1, 300_000_100)
    assert {:ok, _, _} = Store.schedule(ctx.handle.epoch, 100, 0)
    assert {:error, :checkpoint_lost} = Store.close(List.last(refs))
  end

  test "paused controls remain bounded across timeouts and caller death" do
    ctx = start_store()
    assert {:error, :timeout} = Store.checkpoint(0)

    paused(ctx, fn ->
      for _ <- 1..3, do: assert({:error, :timeout} = Store.checkpoint(1))
      caller = start_supervised!({Task, fn -> Store.checkpoint() end})
      monitor = Process.monitor(caller)

      eventually(fn ->
        {:messages, mailbox} = Process.info(ctx.writer, :messages)
        Enum.count(mailbox, &match?({:"$gen_call", _, _}, &1)) == 4
      end)

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
      for _ <- 1..100, do: assert({:error, :busy} = Store.checkpoint())
      assert {:message_queue_len, count} = Process.info(ctx.writer, :message_queue_len)
      assert count <= 5
    end)

    eventually(fn -> match?(%{latest_seq: 0}, Store.checkpoint()) end)
  end

  test "history and staging return to bounded storage over repeated load and expiry" do
    ctx = start_store(max_count: 64, max_age_us: 10, capacity: 64)

    samples =
      for round <- 1..12 do
        paused(ctx, fn ->
          for _ <- 1..64, do: assert(:ok = Store.stage(ctx.handle, ctx.row))
        end)

        total = round * 64
        cp = await_count(total)
        assert cp.latest_seq - cp.evicted_through == 64
        :atomics.put(ctx.clock, 1, round * 10)
        assert %{bytes: 0, evicted_through: ^total} = Store.checkpoint()
        :erlang.garbage_collect(ctx.writer)
        {:memory, bytes} = Process.info(ctx.writer, :memory)
        {bytes, :ets.info(ctx.handle.slots, :memory), :ets.info(Store.History, :memory)}
      end

    {_, slots, history} = hd(samples)

    for {memory, slots_now, history_now} <- samples do
      assert slots_now <= slots + 128
      assert history_now <= history + 128
      assert memory < 1_000_000
    end
  end

  test "private and already committed rows cannot enter ordinary staging or bypass the writer" do
    ctx = start_store()
    point = trace(ctx.handle.epoch)
    {:ok, committed} = Event.commit(ctx.row, ctx.handle.epoch, 42)
    assert {:error, :fenced} = Store.stage(ctx.handle, point)
    assert {:error, :fenced} = Store.stage(ctx.handle, committed)
    assert {:error, :fenced} = Store.commit(ctx.row, 0)
    assert {:error, :fenced} = Store.stage_trace(ctx.handle, point, make_ref())
    assert %{pending: 0, latest_seq: 0} = Store.checkpoint()
  end

  test "trace credits are rechecked at commit, private rows count in scans and pressure stays separate" do
    ctx = start_store(trace_sink: __MODULE__, capacity: 2)
    :ets.new(__MODULE__, [:named_table, :public])
    point = trace(ctx.handle.epoch)
    credit = make_ref()
    revoked = make_ref()
    for ref <- [credit, revoked], do: :ets.insert(__MODULE__, {ref, self(), point})
    assert {:error, :fenced} = Store.stage_trace(ctx.handle, point, make_ref())

    paused(ctx, fn ->
      assert :ok = Store.stage_trace(ctx.handle, point, revoked)
      assert :ok = Store.stage_trace(ctx.handle, point, credit)
      assert {:error, :sink_backpressure} = Store.stage_trace(ctx.handle, point, credit)
      :ets.update_element(__MODULE__, revoked, {3, :closed})
    end)

    assert_receive {^revoked, {:error, :fenced}}, 1000
    assert_receive {^credit, {:ok, %{seq: "1", trace_seq: 1} = ack}}, 1000
    assert ack.event_id == point.payload["event_id"]
    assert ack.span_id == point.payload["span_id"]
    assert Store.checkpoint().losses == %{}
    assert {:ok, %{examined_through: 1, rows: [private]}} = scan(ctx, 0, 1)
    assert :hidden = Event.public(private)
    assert {:error, :fenced} = Store.stage_trace(ctx.handle, point, credit)
    assert %{latest_seq: 1} = Store.checkpoint()
  end

  @impl TraceSink
  def admit(credit, row) do
    case :ets.lookup(__MODULE__, credit) do
      [{_, _, ^row}] -> :ok
      _ -> {:error, :fenced}
    end
  end

  @impl TraceSink
  def fence(credit, row, _now) do
    with :ok <- admit(credit, row) do
      :ets.update_element(__MODULE__, credit, {3, :spent})
      :ok
    end
  end

  @impl TraceSink
  def acknowledge(credit, result) do
    send(:ets.lookup_element(__MODULE__, credit, 2), {credit, result})
    :ok
  end
end
