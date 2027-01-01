defmodule GoodBase.Observability.CollectorTest.Operations do
  @moduledoc false
  @behaviour GoodBase.Features.Source

  @impl true
  def feature do
    %{
      id: "observed",
      units: [
        %{
          id: "observed.all",
          name: "Every observed operation",
          operations: :persistent_term.get(__MODULE__),
          outcomes: %{success: "the call is counted"}
        }
      ]
    }
  end
end

defmodule GoodBase.Observability.CollectorTest do
  use ExUnit.Case, async: false

  alias GoodBase.{Features, Instrumentation}
  alias GoodBase.Observability.Collector
  alias GoodBase.Observability.CollectorTest.Operations

  @start ~U[2026-12-21 12:00:00Z]
  @stop [:goodbase, :operation, :stop]
  @metadata %{
    name: "members.invite",
    version: 1,
    revision: 1,
    impersonating?: false,
    outcome: :success
  }
  @timing %{duration: System.convert_time_unit(1_000, :microsecond, :native)}
  @outcomes ~w(success accepted invalid rejected cancelled failed unknown exception)a
  # Two observed operations, two windows, eight outcomes.
  @rows 32

  setup do
    observe(["members.invite", {"orders.checkout", 2}])
    time = :atomics.new(2, [])

    opts = [
      clock: fn -> DateTime.to_unix(@start) + :atomics.get(time, 1) end,
      monotonic: fn -> :atomics.get(time, 2) end
    ]

    pid = start_supervised!({Collector, opts})
    %{pid: pid, opts: opts, time: time}
  end

  for phase <- [:startup, :repair] do
    test "#{phase} crossing :59 marks the minute of a missed event partial", %{
      opts: opts,
      time: time
    } do
      stop_supervised!(Collector)
      parent = self()

      clock = fn ->
        now = opts[:clock].()

        if now == DateTime.to_unix(@start) + 119 and is_nil(handler()) do
          :atomics.put(time, 1, 120)
          :atomics.put(time, 2, 120)
          :telemetry.execute(@stop, @timing, @metadata)
          send(parent, :missed)
        end

        now
      end

      if unquote(phase) == :startup, do: :atomics.put(time, 1, 119)
      start_supervised!({Collector, Keyword.put(opts, :clock, clock)})

      if unquote(phase) == :repair do
        advance(time, 60)
        next()
        :ok = :telemetry.detach(handler().id)
        advance(time, 119)
      end

      assert_received :missed
      Collector.tick()
      assert {:ok, %{coverage: :partial}, gaps} = next()
      assert gaps == [{DateTime.add(@start, 60), DateTime.add(@start, 180)}]
      assert Collector.status().coverage == :partial
      advance(time, 180)
      assert {:ok, %{coverage: :partial, rows: []}, []} = next()
      assert Collector.status().coverage == :complete
    end
  end

  test "replays invitation fixture through telemetry", %{time: time} do
    {fixture, _} = Code.eval_file("fixtures/invitation_minutes.exs", __DIR__)
    samples = [{"c", :unknown, 100, 1} | fixture.samples]
    expected = [{"c", :unknown, 1, 100, %{0 => 1}} | fixture.rows]

    for {%{collector: id}, i} <- Enum.with_index(fixture.collectors, 1) do
      for {^id, outcome, us, repetitions} <- samples, _ <- 1..repetitions do
        event = if outcome == :exception, do: [:goodbase, :operation, :exception], else: @stop
        timing = %{duration: System.convert_time_unit(us, :microsecond, :native)}
        :telemetry.execute(event, timing, %{@metadata | outcome: outcome})
      end

      advance(time, i * 60)
      assert {:ok, %{rows: rows, build_id: build}, []} = next()
      assert build == Instrumentation.build_id()

      oracle =
        for {^id, outcome, count, sum, bins} <- expected do
          %{
            metric: fixture.metric,
            subject: fixture.subject,
            revision: fixture.revision,
            layout: fixture.layout,
            outcome: Atom.to_string(outcome),
            count: count,
            timed_count: count,
            sum_us: sum,
            bins: for(index <- 0..60, do: Map.get(bins, index, 0))
          }
        end

      assert Enum.sort(rows) == Enum.sort(oracle)
    end
  end

  test "counts real stop and exception events once, ignoring starts and other revisions", %{
    time: time
  } do
    Instrumentation.operation(nil, "members.invite", fn -> :ok end)
    Instrumentation.operation(nil, "members.invite", [revision: 2], fn -> :ok end)

    assert_raise RuntimeError, fn ->
      Instrumentation.operation(nil, "members.invite", fn -> raise "failure" end)
    end

    advance(time, 60)
    assert {:ok, %{minute: @start, coverage: :partial, rows: rows}, []} = next()

    assert Enum.sort(Enum.map(rows, &{&1.outcome, &1.count, &1.timed_count})) ==
             [{"exception", 1, 1}, {"success", 1, 1}]
  end

  test "only bounded labels survive and malformed timings do not corrupt latency", %{time: time} do
    huge = String.duplicate("private", 100_000)

    for metadata <- [
          %{@metadata | impersonating?: true},
          Map.delete(@metadata, :impersonating?),
          %{@metadata | version: 2},
          %{@metadata | name: huge},
          %{@metadata | outcome: huge},
          %{@metadata | outcome: :exception}
        ] do
      :telemetry.execute(@stop, @timing, metadata)
    end

    :telemetry.execute([:goodbase, :operation, :exception], @timing, @metadata)

    for timing <- [@timing, %{}, %{duration: -1}, %{duration: Integer.pow(2, 10_000)}] do
      :telemetry.execute(@stop, timing, Map.put(@metadata, :build_id, huge))
    end

    assert :ets.info(handler().config.table, :size) == @rows
    advance(time, 60)
    assert {:ok, %{rows: [row]}, []} = next()

    assert row == %{
             metric: "operation",
             subject: "members.invite",
             revision: 1,
             layout: 1,
             outcome: "success",
             count: 4,
             timed_count: 1,
             sum_us: 1_000,
             bins: List.replace_at(List.duplicate(0, 61), 10, 1)
           }
  end

  test "concurrent updates racing a seal are either wholly included or dropped", %{time: time} do
    config = %{handler().config | clock: fn -> DateTime.to_unix(@start) end}
    stale = fn -> Collector.handle_event(@stop, @timing, @metadata, config) end
    stale.()

    tasks = for _ <- 1..8, do: Task.async(fn -> for _ <- 1..500, do: stale.() end)
    advance(time, 60)
    Task.await_many(tasks)
    stale.()

    assert Collector.status().invalid_intervals == [{@start, DateTime.add(@start, 60)}]
    assert {:ok, %{rows: [row]}, [{@start, end_minute}]} = next()
    assert end_minute == DateTime.add(@start, 60)
    assert row.count + Collector.status().dropped == 4_002
    assert Collector.status().invalid_intervals == []
    assert row.count == row.timed_count
    assert row.sum_us == row.count * 1_000
    assert Enum.at(row.bins, 10) == row.count
    assert :ets.info(config.table, :size) == @rows
    advance(time, 120)
    assert {:ok, %{rows: []}, []} = next()
  end

  test "drains disjoint late losses independently of frozen rows", %{time: time} do
    for i <- 1..5, do: advance(time, i * 60)
    config = handler().config

    tasks =
      for i <- [0, 2, 4] do
        Task.async(fn ->
          stale = %{config | clock: fn -> DateTime.to_unix(@start) + i * 60 end}
          Collector.handle_event(@stop, @timing, @metadata, stale)
        end)
      end

    first = gaps()
    Task.await_many(tasks)

    assert Enum.sort(first ++ gaps()) ==
             for(
               i <- [0, 2, 4],
               do: {DateTime.add(@start, i * 60), DateTime.add(@start, (i + 1) * 60)}
             )

    assert %{queued: 5, dropped: 3, invalid_intervals: []} = Collector.status()
    assert :ets.info(config.table, :size) == @rows
  end

  test "overflow bounds gap storage without losing any affected minute", %{time: time} do
    for i <- 1..105, do: advance(time, i * 60)
    gaps = gaps()
    assert length(gaps) <= 32

    for i <- 0..99 do
      minute = DateTime.add(@start, i * 60)

      assert Enum.any?(gaps, fn {a, b} ->
               DateTime.compare(a, minute) != :gt and DateTime.before?(minute, b)
             end)
    end

    assert gaps() == []
    assert %{evictions: 100, queued: 5} = Collector.status()
  end

  test "the next minute is open before rotation, and rollback never reopens a minute", %{
    time: time
  } do
    :atomics.put(time, 1, 60)
    :telemetry.execute(@stop, @timing, @metadata)
    advance(time, 60)
    assert {:ok, %{rows: []}, []} = next()
    assert Collector.status().coverage == :complete

    :atomics.put(time, 1, 0)
    Collector.tick()
    :telemetry.execute(@stop, @timing, @metadata)
    Collector.tick()
    assert %{coverage: :partial, dropped: 1, clock_jumps: 1} = Collector.status()
    assert {:ok, %{gaps_only: true, rows: []}, gaps} = next()
    assert {@start, DateTime.add(@start, 120)} in gaps

    advance(time, 120)
    assert {:ok, %{coverage: :partial, rows: [%{count: 1}], minute: minute}, _} = next()
    assert minute == DateTime.add(@start, 60)
  end

  test "a forward jump seals only allocated slots and preserves pre-tick samples", %{time: time} do
    advance(time, 60)
    next()
    :atomics.put(time, 1, 120)
    :telemetry.execute(@stop, @timing, @metadata)
    :atomics.put(time, 1, 60_000)
    :telemetry.execute(@stop, @timing, @metadata)
    Collector.tick()

    assert %{queued: 2, dropped: 1, skipped_minutes: 997, coverage: :partial} = Collector.status()
    assert {:ok, %{coverage: :partial, rows: []}, [_ | _]} = next()
    assert {:ok, %{coverage: :partial, rows: [%{count: 1}]}, []} = next()
    assert :ets.info(handler().config.table, :size) == @rows
  end

  test "a checkout that times out in the mailbox retains the minute and gaps until ack", %{
    pid: pid,
    time: time
  } do
    :telemetry.execute(@stop, @timing, @metadata)
    advance(time, 60)
    stale = %{handler().config | clock: fn -> DateTime.to_unix(@start) end}
    Collector.handle_event(@stop, @timing, @metadata, stale)

    :sys.suspend(pid)

    try do
      assert {:timeout, _} = catch_exit(GenServer.call(pid, {:checkout, :normal}, 10))
    after
      :sys.resume(pid)
    end

    assert Collector.status().queued == 0
    for i <- 2..7, do: advance(time, i * 60)
    assert %{queued: 5, evictions: 1} = Collector.status()

    assert {:ok, %{minute: @start, rows: [%{count: 1}]} = batch, [{@start, _}]} =
             Collector.checkout()

    assert {:ok, ^batch, _} = Collector.checkout()
    Collector.ack(batch.batch_id)
    assert {:ok, next, [_]} = Collector.checkout()
    assert next.minute == DateTime.add(@start, 120)
    Collector.ack(batch.batch_id)
    assert {:ok, ^next, _} = Collector.checkout()
  end

  test "shutdown hands over sealed minutes, then the open minute once, each until ack", %{
    time: time
  } do
    advance(time, 60)
    :telemetry.execute(@stop, @timing, @metadata)

    assert {:ok, %{minute: @start, rows: []} = sealed, []} = Collector.checkout(:shutdown)
    assert {:ok, ^sealed, []} = Collector.checkout(:shutdown)
    :ok = Collector.ack(sealed.batch_id)

    assert {:ok, %{shutdown: true, coverage: :partial, rows: [%{count: 1}]} = final, []} =
             Collector.checkout(:shutdown)

    assert final.minute == DateTime.add(@start, 60)
    assert {:ok, ^final, []} = Collector.checkout(:shutdown)
    :ok = Collector.ack(final.batch_id)
    assert :empty = Collector.checkout(:shutdown)

    :telemetry.execute(@stop, @timing, @metadata)
    assert {:ok, %{gaps_only: true, rows: []}, [{first, last}]} = next(:shutdown)
    assert {first, last} == {DateTime.add(@start, 60), DateTime.add(@start, 120)}
    assert %{dropped: 1, queued: 0} = Collector.status()
    advance(time, 120)
    assert :empty = Collector.checkout()
  end

  test "evicts oldest minutes including empty heartbeats", %{time: time} do
    for i <- 1..7, do: advance(time, i * 60)
    assert %{queued: 5, evictions: 2} = Collector.status()

    assert {:ok, %{minute: minute, coverage: :complete, rows: []}, gaps} = next()
    assert minute == DateTime.add(@start, 120)

    assert gaps == [
             {@start, DateTime.add(@start, 60)},
             {DateTime.add(@start, 60), DateTime.add(@start, 120)}
           ]

    for i <- 3..6 do
      assert {:ok, %{minute: minute, coverage: :complete, rows: []}, []} = next()
      assert minute == DateTime.add(@start, i * 60)
    end

    assert :empty = Collector.checkout()
  end

  test "counts only owned failures and repairs both subscriptions", %{time: time} do
    advance(time, 60)
    next()
    id = handler().id
    :ok = :telemetry.detach(id)

    for failed <- [id, :unrelated] do
      :telemetry.execute([:telemetry, :handler, :failure], %{}, %{
        handler_id: failed,
        reason: "private"
      })
    end

    :ok = :telemetry.detach({Collector, :monitor})
    Collector.tick()
    assert %{detachments: 1, handler_failures: 1, coverage: :partial} = Collector.status()
    :telemetry.execute(@stop, @timing, @metadata)
    advance(time, 120)
    assert {:ok, %{coverage: :partial, rows: [%{count: 1}]}, _} = next()
    :telemetry.execute([:telemetry, :handler, :failure], %{}, %{handler_id: id})
    assert Collector.status().handler_failures == 2
  end

  test "a restarted collector rejects stale callbacks and owns exactly one subscription",
       context do
    %{pid: pid, opts: opts, time: time} = context
    assert {:error, {:already_started, ^pid}} = Collector.start_link()
    advance(time, 60)
    old = handler()
    previous = Collector.status().collector_id
    stop_supervised!(Collector)
    refute handler()
    start_supervised!({Collector, opts})
    refute Collector.status().collector_id == previous
    assert handler().id == old.id
    Collector.handle_event(@stop, @timing, @metadata, old.config)
    :telemetry.execute(@stop, @timing, @metadata)
    advance(time, 120)
    assert {:ok, %{coverage: :partial, rows: [%{count: 1}]}, _} = next()
  end

  test "two operations keep separate counts, and only observed operations are counted", %{
    time: time
  } do
    invalid = [revision: 2, classify: fn _ -> :invalid end]
    for _ <- 1..3, do: Instrumentation.operation(nil, "members.invite", fn -> :ok end)
    for _ <- 1..2, do: Instrumentation.operation(nil, "orders.checkout", invalid, fn -> :ok end)
    Instrumentation.operation(nil, "orders.checkout", fn -> :ok end)
    Instrumentation.operation(nil, "orders.refund", fn -> :ok end)

    advance(time, 60)
    assert {:ok, %{rows: rows, operations: operations}, []} = next()
    assert operations == [{"members.invite", 1}, {"orders.checkout", 2}]

    assert Enum.sort(Enum.map(rows, &{&1.subject, &1.revision, &1.outcome, &1.count})) == [
             {"members.invite", 1, "success", 3},
             {"orders.checkout", 2, "invalid", 2}
           ]
  end

  test "keeps all eight outcomes apart", %{time: time} do
    for outcome <- @outcomes -- [:exception] do
      opts = [revision: 2, classify: fn _ -> outcome end]
      Instrumentation.operation(nil, "orders.checkout", opts, fn -> :ok end)
    end

    assert_raise RuntimeError, fn ->
      Instrumentation.operation(nil, "orders.checkout", [revision: 2], fn -> raise "failure" end)
    end

    advance(time, 60)
    assert {:ok, %{rows: rows}, []} = next()
    assert Enum.sort(Enum.map(rows, & &1.outcome)) == Enum.sort(Enum.map(@outcomes, &to_string/1))
    assert Enum.all?(rows, &(&1.subject == "orders.checkout" and &1.count == 1))
  end

  test "with nothing observed, minutes have no operations and no rows", %{opts: opts, time: time} do
    stop_supervised!(Collector)
    observe(["members.invite"], observe: %{"members.invite" => false})
    start_supervised!({Collector, opts})
    assert :ets.info(handler().config.table, :size) == 0
    Instrumentation.operation(nil, "members.invite", fn -> :ok end)
    advance(time, 60)
    assert {:ok, %{rows: [], operations: []}, []} = next()
    assert Collector.status().dropped == 0
  end

  test "the collector started at boot observes the catalog published at boot", %{
    opts: opts,
    time: time
  } do
    stop_supervised!(Collector)
    Features.publish!()
    assert {:ok, _} = Features.slot("members.invite", 1)
    start_supervised!({Collector, opts})
    assert :ets.info(handler().config.table, :size) == map_size(Features.observed()) * 16
    Instrumentation.operation(nil, "members.invite", fn -> :ok end)
    advance(time, 60)
    assert {:ok, %{rows: [%{subject: "members.invite", count: 1}]}, []} = next()
  end

  test "the handler costs the same with 1 and 32 observed operations", %{opts: opts} do
    stop_supervised!(Collector)
    # The last name in term order is the last key a small map compares.
    metadata = %{@metadata | name: "zz.last"}
    minute = div(DateTime.to_unix(@start), 60)

    [one, many] =
      for names <- [["zz.last"], Enum.map(1..31, &"op#{&1}") ++ ["zz.last"]] do
        observe(names)
        start_supervised!({Collector, opts})
        config = handler().config
        cost = reductions(fn -> Collector.handle_event(@stop, @timing, metadata, config) end)
        {:ok, slot} = Features.slot("zz.last", 1)
        assert slot == length(names) - 1
        [row] = :ets.lookup(config.table, {minute, slot, :success})
        assert elem(row, 1) == 1_001
        stop_supervised!(Collector)
        cost
      end

    assert_in_delta many, one, one * 0.1
  end

  # Checks out and acknowledges one batch, as the writer does after a write.
  defp next(mode \\ :normal) do
    with {:ok, batch, gaps} <- Collector.checkout(mode) do
      assert batch.gaps == gaps
      :ok = Collector.ack(batch.batch_id)
      {:ok, batch, gaps}
    end
  end

  defp gaps do
    case next(:gaps) do
      {:ok, %{gaps_only: true, rows: []}, gaps} -> gaps
      :empty -> []
    end
  end

  defp reductions(fun) do
    fun.()
    {:reductions, before} = Process.info(self(), :reductions)
    for _ <- 1..1_000, do: fun.()
    {:reductions, later} = Process.info(self(), :reductions)
    (later - before) / 1_000
  end

  defp observe(operations, opts \\ []) do
    :persistent_term.put(Operations, operations)
    on_exit(fn -> Features.publish!() end)
    Features.publish!([sources: [{"collector test", Operations}], strict: true] ++ opts)
  end

  defp advance(time, seconds) do
    :atomics.put(time, 1, seconds)
    :atomics.put(time, 2, seconds)
    Collector.tick()
  end

  defp handler do
    Enum.find(:telemetry.list_handlers(@stop), &(&1.id == {Collector, :operations}))
  end
end
