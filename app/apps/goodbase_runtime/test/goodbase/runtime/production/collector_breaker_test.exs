defmodule GoodBase.Runtime.Production.CollectorBreakerTest do
  use ExUnit.Case, async: false

  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.Instrumentation
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Collector, EventBuffer, OperationDetail, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.Collector.Breaker
  alias Phoenix.LiveView.Socket

  @second 1_000_000_000
  @limit 32 * 1024 * 1024
  @private "private-marker"
  @repo_query [:goodbase, :repo, :query]
  @limit_ns Breaker.limit_ns()
  # Each event of a two-event save costs this, so the save's root is just over the limit.
  @slow div(@limit_ns, 2) + 1

  test "one percent and three roots over the limit, missed windows and exact memory threshold" do
    table = :ets.new(__MODULE__, [])
    state = Breaker.new(0)
    Breaker.publish(state, table)
    {_, :closed, first} = Breaker.enter(table, 0)
    for _ <- 1..297, do: Breaker.record(first, @limit_ns)
    for _ <- 1..3, do: Breaker.record(first, @limit_ns + 1)
    {_, :closed, second} = Breaker.enter(table, 10 * @second)
    for _ <- 1..196, do: Breaker.record(second, 1)
    for _ <- 1..3, do: Breaker.record(second, @limit_ns + 1)
    assert :ok = Breaker.record(nil, @limit_ns + 1)
    state = Breaker.check(state, 10 * @second, @limit - 1)

    assert %{last_window: window, consecutive: 0, limit_ns: @limit_ns} = Breaker.status(state)

    assert window == %{
             roots: 300,
             roots_over_limit: 3,
             runtime_ns: 300 * @limit_ns + 3,
             verdict: :below
           }

    state = Breaker.check(state, 20 * @second, 0)

    assert %{mode: :closed, consecutive: 1, last_window: %{roots: 199, verdict: :above}} =
             Breaker.status(state)

    # Every root of this window is over the limit, but two is under the minimum of three.
    Breaker.publish(state, table)
    {_, :closed, third} = Breaker.enter(table, 20 * @second)
    for _ <- 1..2, do: Breaker.record(third, @limit_ns + 1)
    state = Breaker.check(state, 30 * @second, 0)

    assert %{mode: :closed, consecutive: 0, last_window: %{roots_over_limit: 2, verdict: :below}} =
             Breaker.status(state)

    state = Breaker.check(state, 40 * @second, 0)
    assert %{mode: :closed, consecutive: 0, last_window: last} = Breaker.status(state)
    assert last == %{roots: 0, roots_over_limit: 0, runtime_ns: 0, verdict: :empty}
    state = Breaker.check(state, 100 * @second, 0)
    assert %{mode: :closed, consecutive: 0} = Breaker.status(state)
    state = Breaker.check(state, 100 * @second, @limit)
    assert %{mode: :open, reason: :memory} = Breaker.status(state)
  end

  test "a delayed check reports both sampled windows at their own deadlines" do
    table = :ets.new(__MODULE__, [])
    state = Breaker.new(0)
    Breaker.publish(state, table)
    {_, :closed, first} = Breaker.enter(table, 0)
    {_, :closed, second} = Breaker.enter(table, 10 * @second)
    Breaker.record(first, 1)
    for _ <- 1..3, do: Breaker.record(second, @limit_ns + 1)

    # Windows ending at 30 through 90 seconds were never sampled.
    state = Breaker.check(state, 95 * @second, 0)

    assert state.windows == [
             %{
               mode: :closed,
               deadline_ns: 10 * @second,
               roots: 1,
               roots_over_limit: 0,
               runtime_ns: 1,
               verdict: :below,
               decision: :advance,
               consecutive: 0
             },
             %{
               mode: :closed,
               deadline_ns: 20 * @second,
               roots: 3,
               roots_over_limit: 3,
               runtime_ns: 3 * (@limit_ns + 1),
               verdict: :above,
               decision: :advance,
               consecutive: 1
             }
           ]

    refute Map.has_key?(Breaker.status(state), :windows)
    assert %{windows: []} = state = Breaker.check(state, 96 * @second, 0)

    # The skipped windows broke the streak, so this one starts again at one.
    Breaker.publish(state, table)
    {_, :closed, bucket} = Breaker.enter(table, 96 * @second)
    for _ <- 1..3, do: Breaker.record(bucket, @limit_ns + 1)

    assert %{mode: :closed, windows: [window]} =
             state = Breaker.check(state, 100 * @second, 0)

    assert %{deadline_ns: 100 * @second, decision: :advance, consecutive: 1} ==
             Map.take(window, [:deadline_ns, :decision, :consecutive])

    assert %{mode: :open, windows: []} = Breaker.check(state, 110 * @second, @limit)
  end

  describe "live collector" do
    setup :start_collector

    test "two costly windows shed pending ingress, preserve sealed reads and isolate losses",
         ctx do
      save(ctx.a, @slow)
      slow_roots(ctx)
      assert %{observations: [sealed]} = page(ctx, ctx.a)
      assert %{mode: :closed, consecutive: 1, last_window: window} = check(ctx, 10)
      # The start and the stop each cost @slow, and only their sum is over the limit.
      assert window == %{
               roots: 3,
               roots_over_limit: 3,
               runtime_ns: 2 * @slow + 2 * (@limit_ns + 1),
               verdict: :above
             }

      :sys.suspend(ctx.writer)

      try do
        save(ctx.a, @slow)
        slow_roots(ctx)
        assert %{mode: :open, reason: :cost, trips: 1} = check(ctx, 20)
        assert_received :shed
        save(ctx.a)
        save(%{ctx.b | socket: %{ctx.b.socket | transport_pid: nil}})

        # Four events were suppressed, but only one identified a tenant's root.
        assert %{
                 suppressed_callbacks: 4,
                 suppressed_events: 4,
                 rejected_roots: %{overload: 1, sampling: 0},
                 staged_rows_shed: 2
               } = Collector.status()
      after
        :sys.resume(ctx.writer)
      end

      assert %{observations: [^sealed], losses: %{overload: 3}} = page(ctx, ctx.a)
      assert %{observations: [], losses: losses} = page(ctx, ctx.b)
      assert losses == %{}
      assert %{mode: :open} = check(ctx, 79)
      refute_received :shed
      assert %{mode: :probe} = check(ctx, 80)
      for tenant <- [ctx.a, ctx.b, ctx.a, ctx.b], do: save(tenant)
      assert %{observations: [_, _], losses: %{sampling: 1}} = page(ctx, ctx.a)
      assert %{observations: [_], losses: %{sampling: 1}} = page(ctx, ctx.b)
      assert %{rejected_roots: %{overload: 1, sampling: 2}} = Collector.status()

      assert %{mode: :closed, last_window: %{roots: 2, verdict: :below}} = check(ctx, 90)
      save(ctx.b)
      save(ctx.b)
      assert %{observations: [_, _, _]} = page(ctx, ctx.b)
    end

    test "a callback with 200 cheap queries trips on its total", ctx do
      # 15 µs per event is far below any per-call limit, but 202 events exceed 2 ms.
      per_event = 15_000
      assert 202 * per_event > @limit_ns
      save(ctx.a, per_event, 200)
      # Two slow roots stay under the minimum, so the window is above only if this save counts.
      slow_roots(ctx)

      assert %{mode: :closed, consecutive: 1, last_window: window} = check(ctx, 10)

      assert window == %{
               roots: 3,
               roots_over_limit: 3,
               runtime_ns: 202 * per_event + 2 * (@limit_ns + 1),
               verdict: :above
             }

      # The first save used up tenant A's EventBuffer admission budget.
      save(ctx.b, per_event, 200)
      slow_roots(ctx)
      assert %{mode: :open, reason: :cost, trips: 1} = check(ctx, 20)
      assert_received :shed
    end

    test "queries outside a tracked callback never reach a window", ctx do
      Process.put(:step, 10 * @limit_ns)
      for _ <- 1..200, do: emit(:query, nil)
      Process.delete(:step)
      save(ctx.a)

      assert %{mode: :closed, last_window: %{roots: 1, roots_over_limit: 0, runtime_ns: 2}} =
               check(ctx, 10)
    end

    test "a probe closes the breaker only with a window below the limit", ctx do
      trip(ctx)
      assert %{mode: :probe} = check(ctx, 80)
      save(ctx.a)
      save(ctx.b, @slow)
      slow_roots(ctx)

      assert %{mode: :open, reason: :probe_failed, trips: 2, last_window: failed} =
               check(ctx, 90)

      assert %{roots: 4, roots_over_limit: 3, verdict: :above} = failed
      assert_received :shed
      assert %{mode: :probe} = check(ctx, 150)
      # The probe skips each tenant's next root, so the slow saves are never recorded.
      for {tenant, ns} <- [{ctx.a, @slow}, {ctx.a, 1}, {ctx.b, @slow}, {ctx.b, 1}],
          do: save(tenant, ns)

      assert %{mode: :closed, trips: 2, last_window: recovered} = check(ctx, 160)
      assert recovered == %{roots: 2, roots_over_limit: 0, runtime_ns: 4, verdict: :below}
    end

    test "window callbacks follow each decision in order even when every one fails", ctx do
      parent = self()

      on_window = fn window ->
        send(parent, {:window, window})

        case window.decision do
          :advance -> raise @private
          :cost -> throw(@private)
          _ -> exit(@private)
        end
      end

      stop_supervised!(Collector)
      opts = Keyword.put(ctx.collector_opts, :on_window, on_window)
      collector = start_supervised!({Collector, opts})
      ctx = %{ctx | collector: collector}

      save(ctx.a, @slow)
      slow_roots(ctx)
      :atomics.put(ctx.time, 1, 10 * @second)
      save(ctx.a, @slow)
      slow_roots(ctx)
      # One late check decides both windows, and the first failure skips neither.
      assert %{mode: :open, reason: :cost, trips: 1} = check(ctx, 25)
      assert_received :shed
      assert [first, second] = windows()

      assert %{mode: :closed, decision: :advance, consecutive: 1, roots: 3} = first
      assert first.deadline_ns == 10 * @second
      assert %{mode: :closed, decision: :cost, consecutive: 2, roots_over_limit: 3} = second
      assert second.deadline_ns == 20 * @second

      assert %{mode: :probe} = check(ctx, 85)
      assert windows() == []
      assert %{mode: :open, reason: :probe_failed} = check(ctx, 97)
      assert [%{mode: :probe, decision: :probe_failed, verdict: :empty} = failed] = windows()
      assert %{roots: 0, roots_over_limit: 0, runtime_ns: 0, consecutive: 0} = failed
      assert failed.deadline_ns == 95 * @second

      assert %{mode: :probe} = check(ctx, 157)
      save(ctx.a)
      assert %{mode: :closed, last_window: summary} = check(ctx, 167)
      assert [%{mode: :probe, decision: :recovered, consecutive: 0} = recovered] = windows()
      assert recovered.deadline_ns == 167 * @second
      assert Map.take(recovered, Map.keys(summary)) == summary
      assert Process.whereis(Collector) == collector
    end

    test "an expired probe admits nothing until checked and a failed probe restarts cooldown",
         ctx do
      trip(ctx)
      assert %{mode: :probe} = check(ctx, 80)
      save(ctx.a, @slow)
      slow_roots(ctx)
      page(ctx, ctx.a)
      :sys.suspend(ctx.collector)

      try do
        :atomics.put(ctx.time, 1, 90 * @second)
        save(ctx.a)
      after
        :sys.resume(ctx.collector)
      end

      assert %{mode: :open, trips: 2, reason: :probe_failed} = check(ctx, 90)
      assert_received :shed
      assert %{losses: %{overload: 1}} = page(ctx, ctx.a)
      assert %{mode: :open} = check(ctx, 149)
      assert %{mode: :probe} = check(ctx, 150)
      assert %{mode: :open, trips: 3, last_window: %{verdict: :empty}} = check(ctx, 160)
    end

    test "a probe cannot complete an interrupted root or exceed half the event budget", ctx do
      save(ctx.a, @slow)
      slow_roots(ctx)
      check(ctx, 10)
      meta = %{socket: ctx.a.socket, event: "save", telemetry_span_context: make_ref()}
      # An unfinished root records nothing, so a finished one trips the breaker.
      save(ctx.a, @slow)
      slow_roots(ctx)
      emit(:start, meta)
      page(ctx, ctx.a)
      assert %{mode: :open} = check(ctx, 20)
      assert %{mode: :probe} = check(ctx, 80)
      emit(:stop, meta)
      assert %{observations: [_, _], losses: %{overload: 1}} = page(ctx, ctx.a)
      assert %{rejected_roots: %{overload: 1}, suppressed_events: 0} = Collector.status()
      for _ <- 1..102, do: save(ctx.b)
      assert %{losses: %{sampling: 52}} = page(ctx, ctx.b)
      # The other loss is a row over the probe rate limit, not a rejected root.
      assert %{rejected_roots: %{sampling: 51}, staged_rows_shed: 0} = Collector.status()
    end

    test "writer binaries and staging ETS count toward actual recorder memory", ctx do
      %{ingress: %{slots: slots}} = :sys.get_state(ctx.writer)
      :ets.insert(slots, {:test, List.duplicate(0, 100_000)})
      bytes = :ets.info(slots, :memory) * :erlang.system_info(:wordsize)
      assert check(ctx, 1).memory_bytes >= bytes
      :ets.delete(slots, :test)

      :sys.replace_state(ctx.writer, fn state ->
        Map.put(state, :pressure, :binary.copy(<<1>>, @limit))
      end)

      assert %{mode: :open, reason: :memory, memory_bytes: size} = check(ctx, 2)
      assert size >= @limit
      assert_received :shed
      assert %{mode: :open, reason: :memory, trips: 2} = check(ctx, 62)
    end

    test "paused owners receive no per-event messages and lease loss ends recovery", ctx do
      trip(ctx)
      :sys.suspend(ctx.collector)
      :sys.suspend(ctx.writer)

      try do
        for _ <- 1..1_000, do: save(ctx.a)

        for pid <- [ctx.writer, ctx.collector] do
          assert {:message_queue_len, size} = Process.info(pid, :message_queue_len)
          assert size <= 1
        end
      after
        :sys.resume(ctx.writer)
        :sys.resume(ctx.collector)
      end

      assert %{losses: %{overload: 1_000}} = page(ctx, ctx.a)
      status = Collector.status()
      assert status.suppressed_callbacks >= 2_000
      refute inspect(status) =~ ctx.a.id
      refute inspect(status) =~ "private-marker"
      assert %{rejected_roots: %{overload: 1_000}} = status
      assert %{mode: :probe} = check(ctx, 80)
      save(ctx.a)
      save(ctx.b)
      assert %{mode: :closed} = check(ctx, 90)
      assert %{observations: [_]} = page(ctx, ctx.b)
      stop_supervised!(Lease)
      assert {:error, :not_found} = EventBuffer.list(ctx.writer, ctx.a.grant)
      assert %{mode: :detached, rejected_roots: %{overload: 1_000}} = check(ctx, 160)
    end

    test "a new collector does not report rejections from an earlier one", ctx do
      save(ctx.a, @slow)
      slow_roots(ctx)
      check(ctx, 10)
      :sys.suspend(ctx.writer)

      try do
        save(ctx.a, @slow)
        slow_roots(ctx)
        check(ctx, 20)
        save(ctx.a)
        status = Collector.status()
        assert %{rejected_roots: %{overload: 1}, staged_rows_shed: rows} = status
        assert rows > 0
      after
        :sys.resume(ctx.writer)
      end

      stop_supervised!(Collector)
      start_supervised!({Collector, ctx.collector_opts})

      assert %{
               suppressed_events: 0,
               rejected_roots: %{overload: 0, sampling: 0},
               staged_rows_shed: 0
             } = Collector.status()
    end
  end

  describe "a trip while an event is being admitted" do
    setup :start_collector

    for phase <- [:start, :stop, :exception], moment <- [:before_insert, :rollback, :shed] do
      test "counts the #{phase} root once at #{moment}", ctx do
        meta = interrupt(ctx, unquote(phase), unquote(moment))
        rows = if unquote(moment) == :before_insert, do: 0, else: 1

        for _ <- 1..2 do
          assert %{rejected_roots: %{overload: 1, sampling: 0}, staged_rows_shed: ^rows} =
                   Collector.status()

          assert %{observations: [], losses: %{overload: 1}} = page(ctx, ctx.a)
          emit(:stop, meta)
        end
      end
    end

    test "counts a start the writer already kept, since its callback is never followed", ctx do
      meta = interrupt(ctx, :start, :consumed)
      emit(:stop, meta)
      assert %{rejected_roots: %{overload: 1}, staged_rows_shed: 0} = Collector.status()
      assert %{observations: [], losses: losses} = page(ctx, ctx.a)
      assert losses == %{}
    end

    for phase <- [:stop, :exception] do
      test "does not count a root whose #{phase} the writer already kept", ctx do
        interrupt(ctx, unquote(phase), :consumed)
        assert %{rejected_roots: %{overload: 0}, staged_rows_shed: 0} = Collector.status()
        assert %{observations: [_], losses: losses} = page(ctx, ctx.a)
        assert losses == %{}
      end
    end

    for {moment, lost} <- [before_insert: 1, rollback: 1, shed: 1, consumed: 0] do
      test "leaves an interrupted query's root to its next event at #{moment}", ctx do
        meta = interrupt(ctx, :query, unquote(moment))
        assert %{rejected_roots: %{overload: 0}} = Collector.status()
        for _ <- 1..2, do: emit(:stop, meta)
        assert %{rejected_roots: %{overload: 1}} = Collector.status()
        assert %{observations: [], losses: %{overload: total}} = page(ctx, ctx.a)
        assert total == unquote(lost) + 1
      end
    end
  end

  describe "invitation operation" do
    @describetag :invite
    setup :start_collector

    test "one operation completes privately and leaves query numbering alone", ctx do
      invite(ctx.a, fn scope ->
        assert {:ok, @private} = operation(scope, fn -> {:ok, @private} end)
        operation(scope, "members.remove", fn -> :ok end)
      end)

      assert_invite(ctx, completed("success"))
      assert %{losses: losses} = page(ctx, ctx.a)
      assert losses == %{}
      assert [{"start", "1"}, {"stop", "2"}] = sequence(ctx)
      refute inspect(Process.get()) =~ ctx.a.id
    end

    test "ordinary invitation saves never trip", ctx do
      # About 0.8 ms per save: start, operation start, 22 queries, operation stop and stop.
      per_event = 30_000

      for window <- 1..3 do
        Process.put(:step, per_event)

        # EventBuffer admits 200 events per account per second and its test clock stands
        # still, so tenant A can open only a few 24-row saves in this test.
        for _ <- 1..2 do
          invite(ctx.a, fn scope ->
            operation(scope, fn -> for _ <- 1..22, do: emit(:query, nil) end)
          end)
        end

        Process.delete(:step)

        assert %{mode: :closed, trips: 0, last_window: last} = check(ctx, 10 * window)

        assert last == %{
                 roots: 2,
                 roots_over_limit: 0,
                 runtime_ns: 2 * 26 * per_event,
                 verdict: :below
               }
      end
    end

    test "raises, throws and unlisted outcomes are told apart", ctx do
      for {fun, expected} <- [
            {fn -> raise @private end, completed("exception")},
            {fn -> throw(@private) end, completed("exception")},
            {fn -> :accepted end, completed("accepted")},
            {fn -> :cancelled end, completed("cancelled")},
            {fn -> :surprise end, completed("unknown")}
          ] do
        invite(ctx.a, fn scope ->
          try do
            Instrumentation.operation(scope, "members.invite", [classify: & &1], fun)
          catch
            _, _ -> :ok
          end
        end)

        assert_invite(ctx, expected)
      end
    end

    test "nested and sequential eligible starts stay ambiguous", ctx do
      ok = fn -> :ok end

      for body <- [
            fn scope -> operation(scope, fn -> operation(scope, ok) end) end,
            fn scope -> for _ <- 1..3, do: operation(scope, ok) end
          ] do
        invite(ctx.a, body)
        assert_invite(ctx, %{"status" => "ambiguous"})
      end
    end

    test "a save without its own operation is incomplete", ctx do
      invite(ctx.a, fn _ -> :ok end)
      assert_invite(ctx, %{"status" => "incomplete"})

      invite(ctx.a, fn scope ->
        Task.await(Task.async(fn -> operation(scope, fn -> :ok end) end))
      end)

      assert_invite(ctx, %{"status" => "incomplete"})
    end

    test "another member, account or an impersonator withdraws the evidence", ctx do
      scope = ctx.a.socket.assigns.current_scope
      other = ctx.b.socket.assigns.current_scope

      for foreign <- [
            other,
            nil,
            put_in(scope.account_user.id, Ecto.UUID.generate()),
            put_in(scope.account_user.locked_at, DateTime.utc_now()),
            %{scope | impersonator: other.user}
          ] do
        invite(ctx.a, fn scope ->
          operation(scope, fn -> :ok end)
          operation(foreign, fn -> :ok end)
        end)

        assert_invite(ctx, nil)
      end
    end

    test "forged and malformed events never complete", ctx do
      incomplete = %{"status" => "incomplete"}
      stop = {:stop, %{duration: 1}, %{}}
      too_long = {:stop, %{duration: System.convert_time_unit(61, :second, :native)}, %{}}

      for {events, expected} <- [
            {[{:start, %{}, %{}}, stop], completed("success")},
            {[{:start, %{}, %{}}, too_long], incomplete},
            {[stop], incomplete},
            {[{:start, %{}, %{}}], incomplete},
            {[{:start, %{}, %{version: 2}}, stop], incomplete},
            {[{:start, %{}, %{revision: 2}}, stop], incomplete},
            {[{:start, %{}, %{build_id: "unknown"}}, stop], incomplete},
            {[{:start, %{}, %{build_id: "another-build"}}, stop], incomplete},
            {[{:start, %{}, %{build_id: nil}}, stop], incomplete},
            {[{:start, %{}, %{}}, {:stop, %{duration: -1}, %{}}, stop], incomplete},
            {[{:start, %{}, %{}}, {:stop, %{}, %{}}], incomplete},
            {[{:start, %{}, %{}}, {:stop, nil, %{}}], incomplete},
            {[{:start, %{}, %{}}, {:stop, %{duration: 1}, %{outcome: @private}}], incomplete},
            {[{:start, %{}, %{}}, {:stop, %{duration: 1}, %{outcome: :exception}}], incomplete},
            {[{:start, %{}, %{}}, {:exception, %{duration: 1}, %{}}], incomplete},
            {[{:start, %{}, %{}}, {:stop, %{duration: 1}, %{revision: 2}}], incomplete},
            {[{:start, %{}, %{}}, {:stop, %{duration: 1}, %{operation_id: "other"}}], incomplete},
            {[{:start, %{}, %{}}, stop, stop], %{"status" => "ambiguous"}},
            {[{:start, %{}, %{operation_id: nil}}, stop], nil},
            {[{:start, %{}, %{impersonating?: true}}, stop], nil}
          ] do
        invite(ctx.a, fn scope ->
          operation(scope, "test.envelope", fn ->
            for {phase, measurements, changes} <- events do
              forge(phase, measurements, Map.merge(genuine(), changes))
            end

            forge(:start, nil, nil)
            forge(:start, %{}, %{})
          end)
        end)

        assert_invite(ctx, expected)
      end
    end

    test "only the opted-in account's component save is armed", ctx do
      for {tenant, changes} <- [
            {ctx.b, %{}},
            {ctx.a, %{event: "validate"}},
            {ctx.a, %{component: __MODULE__}}
          ] do
        invite(tenant, fn scope -> operation(scope, fn -> :ok end) end, changes)
        assert_invite(ctx, nil, tenant)
      end
    end

    test "a terminal after the callback cannot reach the next one", ctx do
      parent = self()

      operation(ctx.a.socket.assigns.current_scope, "test.envelope", fn ->
        late = genuine()
        invite(ctx.a, fn _ -> forge(:start, %{}, late) end)
        assert_invite(ctx, %{"status" => "incomplete"})
        forge(:stop, %{duration: 1}, late)
        invite(ctx.a, fn _ -> forge(:stop, %{duration: 1}, late) end)
        assert_invite(ctx, %{"status" => "incomplete"})
        send(parent, :done)
      end)

      assert_received :done
    end

    test "an expired lease cannot match while its process is suspended", ctx do
      invite(ctx.a, fn scope ->
        page(ctx, ctx.a)
        :sys.suspend(ctx.a.lease)
        :atomics.put(ctx.lease_offset, 1, 5_000)

        try do
          operation(scope, fn -> :ok end)
        after
          :atomics.put(ctx.lease_offset, 1, 0)
          :sys.resume(ctx.a.lease)
        end
      end)

      assert_invite(ctx, nil)
      invite(ctx.a, fn scope -> operation(scope, fn -> :ok end) end)
      assert_invite(ctx, completed("success"))
    end

    test "losing the lease mid-operation leaves nothing behind", ctx do
      invite(ctx.a, fn scope ->
        operation(scope, fn ->
          stop_supervised!(Lease)
          Collector.status()
          :ok
        end)
      end)

      refute inspect(Process.get()) =~ ctx.a.id
      for name <- operations(), do: assert(handlers(name) == [])
      assert {:error, :not_found} = EventBuffer.list(ctx.writer, ctx.a.grant)
    end

    test "a breaker trip or handler repair cannot complete an interrupted save", ctx do
      invite(ctx.a, fn scope ->
        operation(scope, fn ->
          :telemetry.detach(Collector)
          check(ctx, 0)
          :ok
        end)
      end)

      assert %{observations: [], losses: %{handler_down: 1}} = page(ctx, ctx.a)
      for name <- operations(), do: assert([_] = handlers(name))

      invite(ctx.a, fn scope ->
        operation(scope, fn ->
          :sys.replace_state(ctx.writer, &Map.put(&1, :pressure, :binary.copy(<<1>>, @limit)))
          assert %{mode: :open} = check(ctx, 1)
          :ok
        end)
      end)

      assert %{observations: [], losses: %{overload: _}} = page(ctx, ctx.a)
      shed = Collector.status().suppressed_callbacks
      operation(ctx.a.socket.assigns.current_scope, fn -> :ok end)
      assert Collector.status().suppressed_callbacks == shed

      stop_supervised!(Collector)
      for name <- operations(), do: assert(handlers(name) == [])
    end
  end

  describe "without an opted-in account" do
    setup :start_collector

    test "operation events are never attached", ctx do
      for name <- operations(), do: assert(handlers(name) == [])
      :telemetry.detach(Collector)
      check(ctx, 0)
      for name <- operations(), do: assert(handlers(name) == [])
    end
  end

  defp operations,
    do: for(phase <- [:start, :stop, :exception], do: [:goodbase, :operation, phase])

  defp handlers(event),
    do:
      Enum.filter(
        :telemetry.list_handlers(event),
        &(&1.id in [Collector, {Collector, :operation}])
      )

  defp operation(scope, name \\ "members.invite", fun),
    do: Instrumentation.operation(scope, name, fun)

  defp genuine do
    %{
      version: 1,
      name: "members.invite",
      revision: 1,
      operation_id: Instrumentation.current_operation_id(),
      build_id: Instrumentation.build_id(),
      impersonating?: false,
      outcome: :success
    }
  end

  defp forge(phase, measurements, metadata) do
    event = [:goodbase, :operation, phase]
    [handler] = handlers(event)
    assert :ok = handler.function.(event, measurements, metadata, handler.config)
  end

  defp invite(tenant, fun, changes \\ %{}) do
    meta =
      Map.merge(
        %{
          socket: tenant.socket,
          component: GoodBaseWeb.AccountUserFormComponent,
          event: "save",
          telemetry_span_context: make_ref()
        },
        changes
      )

    # Telemetry reads its handlers before it calls them, so a stop can outrun a detach.
    stop = [:phoenix, :live_component, :handle_event, :stop]
    [handler] = handlers([:phoenix, :live_component, :handle_event, :start])
    [last] = handlers(stop)

    handler.function.(
      [:phoenix, :live_component, :handle_event, :start],
      %{},
      meta,
      handler.config
    )

    fun.(tenant.socket.assigns.current_scope)
    duration = System.convert_time_unit(60, :second, :native)
    last.function.(stop, %{duration: duration}, meta, last.config)
  end

  # The supplement is private to the writer, so no read API exposes it.
  defp assert_invite(ctx, expected, tenant \\ nil) do
    tenant = tenant || ctx.a
    page(ctx, tenant)
    state = :sys.get_state(ctx.writer)

    cut =
      state.rings[state.accounts[tenant.id]].roots |> Map.values() |> Enum.max_by(& &1.start_us)

    assert %{phase: "stop", duration_us: duration} = cut.terminal

    case expected do
      %{"status" => "complete"} ->
        assert OperationDetail.valid?(cut.detail, duration)
        assert Map.take(cut.detail, Map.keys(expected)) == expected

      _ ->
        assert cut.detail == expected
    end
  end

  defp sequence(ctx) do
    state = :sys.get_state(ctx.writer)
    rows = state.rings[state.accounts[ctx.a.id]].rows
    for {_, %{payload: row}} <- :queue.to_list(rows), do: {row["phase"], row["emitter_seq"]}
  end

  defp completed(outcome) do
    %{
      "status" => "complete",
      "build_id" => Instrumentation.build_id(),
      "outcome" => outcome
    }
  end

  defp trip(ctx) do
    save(ctx.a, @slow)
    slow_roots(ctx)
    check(ctx, 10)
    save(ctx.a, @slow)
    slow_roots(ctx)
    page(ctx, ctx.a)
    assert %{mode: :open} = check(ctx, 20)
    assert_received :shed
  end

  # Trips after this event passed the gate. The lease clock runs in the producer
  # both before the insert and right after it, so slot occupancy picks the moment.
  defp interrupt(ctx, phase, moment) do
    meta = %{socket: ctx.a.socket, event: "save", telemetry_span_context: make_ref()}

    if phase != :start do
      emit(:start, meta)
      page(ctx, ctx.a)
    end

    %{ingress: %{slots: slots}} = :sys.get_state(ctx.writer)
    :sys.suspend(ctx.writer)
    occupied = if moment == :before_insert, do: 0, else: 1
    Process.put(:trip, {slots, occupied, fn -> trip_at(ctx, moment) end})

    try do
      emit(phase, meta)
    after
      Process.delete(:trip)
      :sys.resume(ctx.writer)
    end

    # The callback swallows failures, so prove that the trip really happened.
    assert_received {:tripped, :open}
    meta
  end

  defp trip_at(ctx, moment) when moment in [:before_insert, :shed] do
    :sys.replace_state(ctx.writer, &Map.put(&1, :pressure, :binary.copy(<<1>>, @limit)))
    check(ctx, 1).mode
  end

  defp trip_at(ctx, :rollback), do: publish_trip(ctx)

  defp trip_at(ctx, :consumed) do
    mode = publish_trip(ctx)
    :sys.resume(ctx.writer)
    page(ctx, ctx.a)
    :sys.suspend(ctx.writer)
    # The shed can advance the fence after commit but before the producer rolls back.
    :atomics.add(ctx.node.fence, 1, 1)
    mode
  end

  # Stops the collector between publishing a trip and shedding staged rows.
  defp publish_trip(ctx) do
    :sys.replace_state(ctx.collector, fn state ->
      breaker = Breaker.check(state.breaker, state.clock.(), @limit)
      Breaker.publish(breaker, state.table)
      %{state | breaker: breaker}
    end).breaker.mode
  end

  defp run_trip do
    with {slots, occupied, trip} <- Process.get(:trip),
         ^occupied <- :ets.info(slots, :size) do
      Process.delete(:trip)
      send(self(), {:tripped, trip.()})
    end
  end

  # Two slow roots outside EventBuffer, so one slow save reaches the window minimum of
  # three without changing what EventBuffer keeps or loses.
  defp slow_roots(ctx) do
    {_, _, bucket} = Breaker.enter(Collector, :atomics.get(ctx.time, 1))
    for _ <- 1..2, do: Breaker.record(bucket, @limit_ns + 1)
  end

  defp check(ctx, seconds) do
    :atomics.put(ctx.time, 1, seconds * @second)
    send(ctx.collector, :check)
    Collector.status()
  end

  defp windows do
    receive do
      {:window, window} -> [window | windows()]
    after
      0 -> []
    end
  end

  defp page(ctx, tenant) do
    assert {:ok, page} = EventBuffer.list(ctx.writer, tenant.grant)
    page
  end

  defp save(tenant, ns \\ 1, queries \\ 0) do
    Process.put(:step, ns)

    meta = %{
      socket: tenant.socket,
      event: "save",
      telemetry_span_context: make_ref(),
      params: %{"secret" => "private-marker"}
    }

    emit(:start, meta)
    for _ <- 1..queries//1, do: emit(:query, meta)
    emit(:stop, meta)
  after
    Process.delete(:step)
  end

  defp emit(:query, _) do
    handler = Enum.find(:telemetry.list_handlers(@repo_query), &(&1.id == Collector))
    meta = %{type: :ecto_sql_query, repo: GoodBase.Repo, query: "SELECT 1", result: {:ok, nil}}
    assert :ok = handler.function.(@repo_query, %{total_time: 1}, meta, handler.config)
  end

  defp emit(phase, meta) do
    event = [:phoenix, :live_view, :handle_event, phase]
    handler = Enum.find(:telemetry.list_handlers(event), &(&1.id == Collector))
    assert :ok = handler.function.(event, %{duration: 1}, meta, handler.config)
  end

  defp start_collector(tags) do
    {scenario, []} = Code.eval_file("../../../fixtures/production/scenario_helper.exs", __DIR__)
    aliases = %{{"GoodBaseWeb.AccountUserFormComponent", "save"} => "members.add"}
    capture = %{aliases: aliases, capture_units: ["members.add"]}
    accounts = scenario.policy[:accounts]

    accounts =
      case tags[:invite] do
        true -> List.update_at(accounts, 0, &Map.merge(&1, capture))
        nil -> accounts
      end

    {:ok, policy} = Policy.parse(Keyword.put(scenario.policy, :accounts, accounts))
    lease_offset = :atomics.new(1, [])

    lease_clock = fn ->
      run_trip()
      System.monotonic_time(:millisecond) + :atomics.get(lease_offset, 1)
    end

    pin = Policy.pin(policy)
    opts = [policy: policy, runtime_id: scenario.trigger.runtime_id]

    sources = %{pin: fn -> pin end, ledger_ready: fn -> :ok end, inactive: fn -> [] end}
    lease = start_supervised!({Lease, policy: policy, sources: sources, clock: lease_clock})

    writer =
      start_supervised!(
        {EventBuffer,
         [lease: lease, grace_ms: 0, clock: fn -> 0 end, utc: fn -> scenario.now end] ++ opts}
      )

    tenants =
      for principal <- scenario.principals do
        id = principal.account_id

        {:ok, _} = EventBuffer.bind(writer, id)

        request =
          TenantGrant.bind(
            %{
              deployment: pin.deployment,
              operation: :observations,
              reason: :investigation,
              runtime_id: scenario.trigger.runtime_id
            },
            principal
          )

        {:ok, grant} = TenantGrant.read(policy, pin, request, principal, scenario.now)

        %{
          id: id,
          lease: lease,
          socket: socket(principal),
          grant: grant
        }
      end

    time = :atomics.new(1, [])
    clock = fn -> :atomics.add_get(time, 1, Process.get(:step, 0)) end
    parent = self()
    extra = [clock: clock, buffer: writer, on_shed: fn -> send(parent, :shed) end]
    collector_opts = extra ++ opts
    collector = start_supervised!({Collector, collector_opts})
    [a, b] = tenants

    %{
      collector: collector,
      collector_opts: collector_opts,
      writer: writer,
      node: EventBuffer.source(writer).node,
      time: time,
      lease_offset: lease_offset,
      a: a,
      b: b
    }
  end

  defp socket(p) do
    account = %Account{id: p.account_id, status: :active}
    user = %User{id: p.grant_id, confirmed_at: ~N[2026-01-01 00:00:00]}
    member = %AccountUser{id: p.user_id, user_id: user.id, account_id: account.id}
    scope = %Scope{account: account, user: user, account_user: member}

    %Socket{
      root_pid: self(),
      transport_pid: self(),
      view: __MODULE__,
      assigns: %{current_account: account, current_scope: scope}
    }
  end
end
