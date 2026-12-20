defmodule GoodBase.Runtime.Observation.AttachmentsTest do
  use ExUnit.Case, async: false

  alias GoodBase.Runtime.Observation.{Attachments, Cuts, Event, Store, Views}

  @process "pr_" <> String.duplicate("1", 32)
  @view "lv_" <> String.duplicate("2", 32)
  @runtime "ri_" <> String.duplicate("3", 32)
  @page %{cursor: nil, limit: 1}

  setup tags do
    writer =
      start_supervised!({Store, trace_sink: Attachments, max_count: tags[:capacity] || 100})

    {:ok, handle} = Store.ingress()
    start_supervised!({Cuts, store: Store, runtime_id: @runtime, enabled: [:lv]})
    target = fn view, process -> view == @view and process == @process end
    start_supervised!({Attachments, target?: target})

    ctx = %{
      epoch: handle.epoch,
      runtime_id: @runtime,
      principal: "owner",
      deadline_us: 60_000_000
    }

    opts = %{selector: :window, ttl_ms: 10_000, grace_ms: tags[:grace] || 0, retry_digest: nil}
    {:ok, session} = Cuts.open(ctx, opts)

    request = %{
      observation_id: session.cut.observation_id,
      view_id: @view,
      process_id: @process,
      owner: self(),
      duration_ms: 5000,
      definitions: %{"d1" => "Example.save/1"},
      request_digest: <<1::256>>,
      header: ~s({"private":"owner"})
    }

    %{ctx: ctx, request: request, opts: opts, writer: writer, handle: handle}
  end

  defp now(lease),
    do:
      System.convert_time_unit(
        System.monotonic_time() - lease.origin_native,
        :native,
        :microsecond
      )

  defp start_run(%{ctx: ctx, request: request}) do
    assert {:ok, lease} = Attachments.reserve(ctx, request)
    at = now(lease)
    assert :ok = Attachments.activate(lease, at)
    {lease, at}
  end

  defp point(n, at), do: %{trace_seq: n, definition_id: "d1", mono_us: at}
  defp write(lease, points), do: Attachments.append(lease, points, now(lease) + 100_000)

  defp read(ctx, lease, page \\ @page),
    do: Attachments.read(ctx, lease.observation_id, lease.trace_id, page)

  defp close(ctx, lease) do
    id = lease.observation_id
    assert :ok = Attachments.prepare_close(ctx.epoch, id)
    assert {:ok, session} = Cuts.stop(ctx, id)
    bounds = session.cut.bounds
    assert :ok = Attachments.closing(ctx.epoch, id, bounds.close_us, bounds.seal_us)
    bounds
  end

  test "acknowledged exact private points, frozen pages, deduplication and window exclusion", t do
    {:ok, other} = Cuts.open(t.ctx, t.opts)
    {lease, at} = start_run(t)
    points = [point(1, at), point(2, at)]
    assert {:ok, [one, two] = acks} = write(lease, points)
    assert {:ok, ^acks} = write(lease, points)
    assert {:ok, ^acks} = Attachments.committed(lease)
    assert {:error, :fenced} = write(lease, [point(1, at + 1)])

    assert {:ok, %{events: [first], next_cursor: cursor, terminal: nil} = page} =
             read(t.ctx, lease)

    assert page.header == t.request.header
    assert first["event_id"] == one.event_id
    assert first["seq"] == one.seq
    assert first["view_id"] == @view
    assert first["evidence"] == "unlinked"
    assert first["at"] == DateTime.to_iso8601(DateTime.add(lease.anchor_utc, at, :microsecond))
    assert first["attrs"]["trace_id"] == lease.trace_id
    refute Map.has_key?(first, "root_id")
    assert {:ok, [_]} = write(lease, [point(3, at)])

    assert {:ok, %{events: [second], next_cursor: nil}} =
             read(t.ctx, lease, %{@page | cursor: cursor})

    assert second["span_id"] == two.span_id
    assert {:error, :not_found} = read(t.ctx, lease, %{@page | cursor: cursor <> "x"})
    assert {:error, :not_found} = read(t.ctx, lease, %{cursor: cursor, limit: 2})
    assert {:error, :not_found} = read(%{t.ctx | principal: "other"}, lease)
    assert {:error, :not_found} = read(t.ctx, %{lease | observation_id: other.cut.observation_id})
    query = %{kind: nil, root_id: nil, limit: 100, traversal: :first}

    for id <- [lease.observation_id, other.cut.observation_id] do
      assert {:ok, %{events: []}} = Cuts.events(t.ctx, id, query)
    end

    assert {:ok, %{rows: rows}} =
             Store.scan(%{epoch: lease.epoch, after_seq: 0, through_seq: 20, limit: 20})

    assert length(rows) == 3
    assert Enum.all?(rows, &(Event.public(&1) == :hidden))
  end

  test "finish cancels queued credits before a retry records confirmed teardown", t do
    {lease, at} = start_run(t)
    :sys.suspend(t.writer)
    task = Task.async(fn -> write(lease, [point(1, at)]) end)

    terminal = %{
      state: :stopped,
      cutoff_us: at,
      disarmed_us: now(lease),
      unknown_tail: true,
      summary: "{}"
    }

    try do
      wait_for_slots(t.handle, 1)
      assert {:error, :busy} = Attachments.finish(lease, terminal)
      assert {:ok, ^terminal} = Attachments.finish(lease, terminal)
      assert {:error, :fenced} = Task.await(task)
    after
      :sys.resume(t.writer)
    end

    assert {:ok, %{events: [], terminal: ^terminal}} = read(t.ctx, lease)
    assert {:ok, _} = Attachments.reserve(t.ctx, t.request)
  end

  test "zero grace interrupts before a suspended writer drains", t do
    {lease, at} = start_run(t)
    :sys.suspend(t.writer)
    task = Task.async(fn -> write(lease, [point(1, at)]) end)

    try do
      wait_for_slots(t.handle, 1)
      assert :ok = Attachments.prepare_close(lease.epoch, lease.observation_id)
    after
      :sys.resume(t.writer)
    end

    bounds = close(t.ctx, lease)
    assert bounds.stop_seq == 0
    token = lease.token
    assert_receive {:observation_closing, ^token, close, close}
    assert_receive {:observation_interrupted, ^token}
    assert {:error, :fenced} = Task.await(task)
    assert {:error, :fenced} = write(lease, [point(1, at)])

    assert {:ok, %{events: [], terminal: %{state: :interrupted, unknown_tail: true}}} =
             read(t.ctx, lease)

    assert :unknown = Attachments.contamination(lease.epoch, at, close)
    assert {:error, :observation_closed} = Attachments.reserve(t.ctx, t.request)
  end

  defp wait_for_slots(handle, n, remaining \\ 50) do
    if :ets.info(handle.slots, :size) != n do
      assert remaining > 0
      Process.sleep(1)
      wait_for_slots(handle, n, remaining - 1)
    end
  end

  @tag grace: 1000
  test "grace accepts only pre-close occurrences and finish freezes the first summary", t do
    {lease, at} = start_run(t)
    b = close(t.ctx, lease)
    assert {:ok, [_]} = write(lease, [point(1, at)])
    assert {:error, :fenced} = write(lease, [point(2, b.close_us)])

    terminal = %{
      state: :stopped,
      cutoff_us: b.close_us,
      disarmed_us: now(lease),
      unknown_tail: false,
      summary: "{}"
    }

    close = b.close_us

    assert {:error, {:closing, ^close}} =
             Attachments.finish(lease, %{terminal | cutoff_us: now(lease)})

    assert {:ok, ^terminal} = Attachments.finish(lease, terminal)
    assert {:ok, ^terminal} = Attachments.finish(lease, %{terminal | state: :failed})
    assert :active = Attachments.contamination(lease.epoch, at, b.close_us)
    assert :clear = Attachments.contamination(lease.epoch, 0, at)
    assert :clear = Attachments.contamination(lease.epoch, terminal.disarmed_us, b.seal_us)
  end

  test "owner loss with no events leaves unknown coverage, reset invalidates handles", t do
    owner = spawn(fn -> Process.sleep(:infinity) end)
    {lease, at} = start_run(%{t | request: %{t.request | owner: owner}})
    assert :active = Attachments.contamination(lease.epoch, at, at + 1)
    ref = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}

    assert {:ok, %{events: [], terminal: %{state: :interrupted, unknown_tail: true}}} =
             read(t.ctx, lease)

    assert :unknown = Attachments.contamination(lease.epoch, at, at + 1)
    assert :ok = Attachments.reset(lease.epoch)
    assert {:error, :recorder_restarted} = read(t.ctx, lease)
    assert {:error, :recorder_restarted} = Attachments.committed(lease)
    assert :unknown = Attachments.contamination(lease.epoch, 0, at)
  end

  @tag capacity: 2
  test "eviction between pages cannot hide loss or erase contamination", t do
    {lease, at} = start_run(t)
    assert {:ok, _} = write(lease, [point(1, at), point(2, at)])
    assert {:ok, %{next_cursor: cursor}} = read(t.ctx, lease)
    assert {:ok, _} = write(lease, [point(3, at), point(4, at)])
    assert {:error, {:history_evicted, 3}} = read(t.ctx, lease, %{@page | cursor: cursor})
    assert :active = Attachments.contamination(lease.epoch, at, now(lease))

    assert {:ok, %{events: [%{"seq" => "3"}, %{"seq" => "4"}]}} =
             Attachments.resume(t.ctx, lease.observation_id, lease.trace_id, 3, 10)
  end

  test "admission validates owner, target, lifetime, reservation size and lease token", t do
    req = t.request
    assert {:error, :not_found} = Attachments.reserve(%{t.ctx | principal: "other"}, req)
    assert {:error, :target_mismatch} = Attachments.reserve(t.ctx, %{req | view_id: nil})
    assert {:error, :lease_expired} = Attachments.reserve(t.ctx, %{req | duration_ms: 15_000})

    assert {:error, :fenced} =
             Attachments.reserve(t.ctx, %{req | header: String.duplicate("x", 16_385)})

    {lease, at} = start_run(t)
    assert {:error, :busy} = Attachments.reserve(t.ctx, req)
    assert {:error, :fenced} = write(%{lease | token: make_ref()}, [point(1, at)])
    assert {:error, :fenced} = write(lease, [point(2, at)])
    assert {:error, :fenced} = write(lease, [%{point(1, at) | definition_id: "d2"}])
    assert {:error, :fenced} = write(lease, List.duplicate(point(1, at), 17))
    assert {:error, :sink_backpressure} = Attachments.append(lease, [point(1, at)], at)
    assert Store.checkpoint().latest_seq == 0
  end

  test "four in-flight batches spend the 64 credits until the writer commits", t do
    {lease, at} = start_run(t)
    :sys.suspend(t.writer)

    tasks =
      try do
        tasks =
          for batch <- 1..4 do
            points = for n <- (batch * 16 - 15)..(batch * 16), do: point(n, at)
            task = Task.async(fn -> write(lease, points) end)
            wait_for_slots(t.handle, batch * 16)
            task
          end

        assert {:error, :sink_backpressure} = write(lease, [point(65, at)])
        assert {:ok, []} = Attachments.committed(lease)
        tasks
      after
        :sys.resume(t.writer)
      end

    for task <- tasks do
      assert {:ok, batch} = Task.await(task)
      assert length(batch) == 16
    end

    assert {:ok, [%{trace_seq: 65}]} = write(lease, [point(65, at)])
    assert {:ok, all} = Attachments.committed(lease)
    assert Enum.map(all, & &1.seq) == Enum.map(1..65, &Integer.to_string/1)
  end

  test "expired active lease interrupts without an entry and rejects late writes", t do
    {lease, at} = start_run(%{t | request: %{t.request | duration_ms: 100}})
    token = lease.token
    assert_receive {:observation_interrupted, ^token}, 500
    assert {:error, :lease_expired} = write(lease, [point(1, at)])
    assert {:ok, %{terminal: %{state: :interrupted}}} = read(t.ctx, lease)
    assert :unknown = Attachments.contamination(lease.epoch, at, now(lease))
    disarmed = now(lease)
    assert :ok = Attachments.disarmed(lease, disarmed)
    assert :clear = Attachments.contamination(lease.epoch, disarmed, disarmed + 1)
    assert :active = Attachments.contamination(lease.epoch, at, disarmed)
    assert {:ok, %{terminal: %{state: :interrupted, disarmed_us: nil}}} = read(t.ctx, lease)
  end

  test "writer loss notifies cleanup and a replacement store rejects old credits", t do
    {lease, at} = start_run(t)
    token = lease.token
    assert :ok = stop_supervised(Store)
    assert_receive {:observation_interrupted, ^token}
    start_supervised!({Store, trace_sink: Attachments})
    assert Store.checkpoint().epoch != lease.epoch
    assert {:error, :recorder_restarted} = write(lease, [point(1, at)])
    assert :unknown = Attachments.contamination(lease.epoch, at, at + 1)
    assert Store.checkpoint().latest_seq == 0
  end

  test "a partial staging failure preserves only the committed prefix", t do
    {lease, at} = start_run(t)
    assert {:error, :fenced} = write(lease, [point(1, at), point(3, at)])
    wait_for_slots(t.handle, 0)
    assert Store.checkpoint().latest_seq == 1
    assert {:ok, [ack]} = Attachments.committed(lease)
    assert {:ok, [^ack, %{trace_seq: 2}]} = write(lease, [point(1, at), point(2, at)])
  end

  test "a live process on another view cannot attach to a targeted cut", t do
    selector = %{view_id: "lv_" <> String.duplicate("4", 32), view: "Example", event: "save"}
    {:ok, session} = Cuts.open(t.ctx, %{t.opts | selector: selector})
    req = %{t.request | observation_id: session.cut.observation_id}
    assert {:error, :target_mismatch} = Attachments.reserve(t.ctx, req)
  end

  test "failed installs keep bounded headers but do not contaminate before activation", t do
    terminal = %{
      state: :failed,
      cutoff_us: nil,
      disarmed_us: nil,
      unknown_tail: false,
      summary: "{}"
    }

    for _ <- 1..8 do
      assert {:ok, lease} = Attachments.reserve(t.ctx, t.request)
      assert {:ok, ^terminal} = Attachments.finish(lease, terminal)
      assert {:ok, %{terminal: ^terminal, events: []}} = read(t.ctx, lease)
    end

    assert {:error, :busy} = Attachments.reserve(t.ctx, t.request)
    assert :clear = Attachments.contamination(t.ctx.epoch, 0, 10_000)
  end

  test "activation rechecks a real monitored binding after the view exits", t do
    stop_supervised!(Attachments)
    pid = spawn(fn -> Process.sleep(:infinity) end)

    labels = %{
      {"lv.event", "view"} => MapSet.new(["Example"]),
      {"lv.event", "event", "Example"} => MapSet.new(["save"])
    }

    server =
      start_supervised!(
        {Views,
         enabled: true,
         name: nil,
         runtime_id: @runtime,
         epoch: t.ctx.epoch,
         origin_native: t.handle.origin_native,
         labels: labels,
         open: &Cuts.open/2,
         get: &Cuts.get/2}
      )

    handle = Views.handle(server)
    hooks = Views.callbacks(handle)
    tag = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

    socket = %Phoenix.LiveView.Socket{
      transport_pid: pid,
      private: %{connect_params: %{"_gb_tab" => tag, "_mounts" => 0}}
    }

    assert :ok = hooks.mount_stop.(hooks.mount_start.(socket), @view, "Example", pid)
    opts = %{view: "Example", event: "save", ttl_ms: 10_000, grace_ms: 0, retry_digest: nil}
    assert {:ok, session} = Views.arm(handle, t.ctx, tag, opts)

    target = fn view, process ->
      Views.process_id(handle, t.ctx, view, fn ^pid -> {:ok, @process} end) == {:ok, process}
    end

    start_supervised!({Attachments, target?: target})
    req = %{t.request | observation_id: session.cut.observation_id}
    assert {:ok, lease} = Attachments.reserve(t.ctx, req)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert {:error, :target_mismatch} = Attachments.activate(lease, now(lease))
    assert :clear = Attachments.contamination(lease.epoch, 0, now(lease))
  end
end
