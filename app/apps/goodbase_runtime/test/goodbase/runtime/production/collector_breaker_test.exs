defmodule GoodBase.Runtime.Production.CollectorBreakerTest do
  use ExUnit.Case, async: false

  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Collector, EventBuffer, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.Collector.Breaker
  alias Phoenix.LiveView.Socket

  @second 1_000_000_000
  @limit 32 * 1024 * 1024

  test "nearest-rank p99, missed windows and exact memory threshold" do
    table = :ets.new(__MODULE__, [])
    state = Breaker.new(0)
    Breaker.publish(state, table)
    {_, :closed, first} = Breaker.enter(table, 0)
    for _ <- 1..99, do: Breaker.sample(first, 100_000)
    Breaker.sample(first, 100_001)
    {_, :closed, second} = Breaker.enter(table, 10 * @second)
    Breaker.sample(second, 100_001)
    state = Breaker.check(state, 10 * @second, @limit - 1)
    assert %{last_window: %{p99: :equal, samples: 100}, consecutive: 0} = Breaker.status(state)
    state = Breaker.check(state, 20 * @second, 0)
    assert %{mode: :closed, consecutive: 1} = Breaker.status(state)
    state = Breaker.check(state, 100 * @second, 0)
    assert %{mode: :closed, consecutive: 0} = Breaker.status(state)
    state = Breaker.check(state, 100 * @second, @limit)
    assert %{mode: :open, reason: :memory} = Breaker.status(state)
  end

  describe "live collector" do
    setup :start_collector

    test "two costly windows shed pending ingress, preserve sealed reads and isolate losses",
         ctx do
      save(ctx.a, 100_001)
      assert %{observations: [sealed]} = page(ctx, ctx.a)
      assert %{mode: :closed, consecutive: 1} = check(ctx, 10)
      :sys.suspend(ctx.writer)

      try do
        save(ctx.a, 100_001)
        assert %{mode: :open, reason: :cost, trips: 1} = check(ctx, 20)
        assert_received :shed
        save(ctx.a)
        save(%{ctx.b | socket: %{ctx.b.socket | transport_pid: nil}})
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

      assert %{mode: :closed, last_window: %{samples: 4, p99: :below}} = check(ctx, 90)
      save(ctx.b)
      save(ctx.b)
      assert %{observations: [_, _, _]} = page(ctx, ctx.b)
    end

    test "an expired probe admits nothing until checked and a failed probe restarts cooldown",
         ctx do
      trip(ctx)
      assert %{mode: :probe} = check(ctx, 80)
      save(ctx.a, 100_000)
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
      assert %{mode: :open, trips: 3, last_window: %{p99: :empty}} = check(ctx, 160)
    end

    test "a probe cannot complete an interrupted root or exceed half the event budget", ctx do
      save(ctx.a, 100_001)
      check(ctx, 10)
      meta = %{socket: ctx.a.socket, event: "save", telemetry_span_context: make_ref()}
      Process.put(:step, 100_001)
      emit(:start, meta)
      Process.delete(:step)
      page(ctx, ctx.a)
      assert %{mode: :open} = check(ctx, 20)
      assert %{mode: :probe} = check(ctx, 80)
      emit(:stop, meta)
      assert %{observations: [_], losses: %{overload: 1}} = page(ctx, ctx.a)
      for _ <- 1..102, do: save(ctx.b)
      assert %{losses: %{sampling: 52}} = page(ctx, ctx.b)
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

    test "paused owners receive no per-event messages and revocation survives recovery", ctx do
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
      stop_supervised!(ctx.a.id)
      assert %{mode: :probe} = check(ctx, 80)
      save(ctx.a)
      save(ctx.b)
      assert %{mode: :closed} = check(ctx, 90)
      assert {:error, :not_found} = EventBuffer.list(ctx.writer, ctx.a.grant)
      assert %{observations: [_]} = page(ctx, ctx.b)
      stop_supervised!(ctx.b.id)
      assert %{mode: :detached} = check(ctx, 160)
    end
  end

  defp trip(ctx) do
    save(ctx.a, 100_001)
    check(ctx, 10)
    save(ctx.a, 100_001)
    page(ctx, ctx.a)
    assert %{mode: :open} = check(ctx, 20)
    assert_received :shed
  end

  defp check(ctx, seconds) do
    :atomics.put(ctx.time, 1, seconds * @second)
    send(ctx.collector, :check)
    Collector.status()
  end

  defp page(ctx, tenant) do
    assert {:ok, page} = EventBuffer.list(ctx.writer, tenant.grant)
    page
  end

  defp save(tenant, ns \\ 1) do
    Process.put(:step, ns)

    meta = %{
      socket: tenant.socket,
      event: "save",
      telemetry_span_context: make_ref(),
      params: %{"secret" => "private-marker"}
    }

    for phase <- [:start, :stop], do: emit(phase, meta)
  after
    Process.delete(:step)
  end

  defp emit(phase, meta) do
    event = [:phoenix, :live_view, :handle_event, phase]
    handler = Enum.find(:telemetry.list_handlers(event), &(&1.id == Collector))
    assert :ok = handler.function.(event, %{duration: 1}, meta, handler.config)
  end

  defp start_collector(_) do
    {scenario, []} = Code.eval_file("../../../fixtures/production/scenario_helper.exs", __DIR__)
    {:ok, policy} = Policy.parse(scenario.policy)
    pin = Policy.pin(policy)
    opts = [policy: policy, runtime_id: scenario.trigger.runtime_id]

    writer =
      start_supervised!(
        {EventBuffer, [grace_ms: 0, clock: fn -> 0 end, utc: fn -> scenario.now end] ++ opts}
      )

    sources = %{
      pin: fn -> pin end,
      ledger_ready: fn -> :ok end,
      account: fn id -> %Account{id: id, status: :active} end
    }

    tenants =
      for principal <- scenario.principals do
        id = principal.account_id

        lease =
          start_supervised!({Lease, policy: policy, account_id: id, sources: sources}, id: id)

        {:ok, binding} = EventBuffer.bind(writer, id, lease)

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
        %{id: id, socket: socket(principal), grant: grant, binding: {lease, binding}}
      end

    time = :atomics.new(1, [])
    clock = fn -> :atomics.add_get(time, 1, Process.get(:step, 0)) end
    parent = self()
    bindings = Map.new(tenants, &{&1.id, &1.binding})
    extra = [clock: clock, bindings: bindings, on_shed: fn -> send(parent, :shed) end]
    collector = start_supervised!({Collector, extra ++ opts})
    [a, b] = tenants
    %{collector: collector, writer: writer, time: time, a: a, b: b}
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
