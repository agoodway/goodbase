ExUnit.start(assert_receive_timeout: 1_000)

defmodule TraceTarget do
  @moduledoc false

  def recurse(0, value), do: value
  def recurse(n, value), do: recurse(n - 1, value)
  def fail(value), do: raise(value)

  def hot do
    receive do
      :halt -> :ok
    after
      0 -> hot()
    end
  end

  def loop do
    receive do
      {from, fun} ->
        fun.()
        send(from, :done)
        loop()
    end
  end
end

defmodule BackendProbe do
  use ExUnit.Case

  alias GoodBase.Runtime.Tracing.Backend

  @mfa {TraceTarget, :recurse, 2}
  @secret "SECRET_CANARY"

  setup do
    %{target: worker(&TraceTarget.loop/0)}
  end

  defp worker(fun) do
    start_supervised!(Supervisor.child_spec({Task, fun}, id: make_ref()))
  end

  defp call(pid, fun \\ fn -> TraceTarget.recurse(0, @secret) end) do
    send(pid, {self(), fun})
    assert_receive :done
  end

  defp plan(target, opts) do
    definitions = Map.new(Keyword.get(opts, :mfas, [@mfa]), &{&1, TraceTarget.module_info(:md5)})
    duration = Keyword.get(opts, :duration, 5_000)

    %{
      target: target,
      writer: Keyword.get(opts, :writer, self()),
      definitions: definitions,
      deadline:
        System.monotonic_time() + System.convert_time_unit(duration, :millisecond, :native),
      max_events: Keyword.get(opts, :max, 500)
    }
  end

  defp reserve(target, opts \\ []) do
    plan = plan(target, opts)
    assert {:ok, run, monitor} = Backend.start(plan)
    assert_receive {Backend, ^run, {:escrow, session, collector}}
    %{run: run, monitor: monitor, session: session, collector: collector, plan: plan}
  end

  defp arm(target, opts \\ []) do
    %{run: run} = lease = reserve(target, opts)
    Backend.arm(run)
    assert_receive {Backend, ^run, {:armed, armed}}
    Map.put(lease, :armed, armed)
  end

  defp stopped(%{run: run, monitor: monitor, session: session}, reason) do
    assert_receive {Backend, ^run, {:stopped, result}}
    assert result.cleanup == :confirmed
    assert result.reason == reason
    assert_receive {:DOWN, ^monitor, :process, _, :normal}
    {:goodbase_runtime, handle} = session
    refute :trace.session_destroy(handle)
    result
  end

  defp batch(%{run: run}) do
    assert_receive {Backend, ^run, {:batch, ref, entries}}
    Backend.ack(run, ref, :ok)
    entries
  end

  test "only exact local and external entries pass the delivery barrier", %{target: target} do
    lease = arm(target, mfas: [@mfa, {TraceTarget, :fail, 1}])
    call(worker(&TraceTarget.loop/0))

    call(target, fn ->
      child = Task.async(fn -> TraceTarget.recurse(0, @secret) end)
      Task.await(child)
      TraceTarget.recurse(2, @secret)
      assert_raise RuntimeError, fn -> TraceTarget.fail(@secret) end
    end)

    Backend.stop(lease.run)
    Backend.stop(lease.run)
    entries = batch(lease)
    result = stopped(lease, :requested)
    refute result.unknown_loss
    assert result.accepted == 4
    assert Enum.map(entries, & &1.mfa) == [@mfa, @mfa, @mfa, {TraceTarget, :fail, 1}]
    assert Enum.map(entries, & &1.trace_seq) == [1, 2, 3, 4]

    for entry <- entries do
      assert map_size(entry) == 3
      assert entry.native_time >= lease.armed and entry.native_time < result.cutoff
    end
  end

  test "cancellation before escrow acknowledgment installs nothing", %{target: target} do
    %{session: {:goodbase_runtime, handle}} = lease = reserve(target)
    assert :trace.info(handle, @mfa, :traced) == {:traced, false}
    assert :trace.info(handle, target, :flags) == {:flags, []}
    Backend.stop(lease.run)
    assert stopped(lease, :requested).armed == nil
  end

  test "invalid plans cannot widen or outlive their reservation", %{target: target} do
    invalid = plan(target, mfas: [{TraceTarget, :_, 2}])
    assert Backend.start(invalid) == {:error, :invalid_selector}
    assert Backend.start(plan(target, duration: 0)) == {:error, :deadline}
    assert Backend.start(plan(target, max: 501)) == {:error, :invalid_selector}
    changed = %{plan(target, []) | definitions: %{@mfa => <<0::128>>}}
    assert Backend.start(changed) == {:error, :code_changed}
  end

  test "guard enforces deadline independently of coordinator", %{target: target} do
    lease = arm(target, duration: 150)
    result = stopped(lease, :deadline)
    assert result.cutoff == lease.plan.deadline
    refute result.unknown_loss
  end

  test "a suspended collector cannot stall cleanup or fake a clean drain", %{target: target} do
    lease = arm(target)
    :erlang.suspend_process(lease.collector)
    call(target)
    Backend.stop(lease.run)
    assert stopped(lease, :drain_timeout).unknown_loss
  end

  test "the count boundary retains the triggering entry", %{target: target} do
    lease = arm(target, max: 2)
    call(target, fn -> TraceTarget.recurse(5, @secret) end)
    assert [%{trace_seq: 1}, %{trace_seq: 2}] = batch(lease)
    assert stopped(lease, :event_limit).accepted == 2
  end

  test "a delayed guard reports the limit after the collector has exited", %{target: target} do
    %{run: {guard, _}} = lease = arm(target, max: 2)
    ref = Process.monitor(lease.collector)
    :erlang.suspend_process(guard)
    call(target, fn -> TraceTarget.recurse(5, @secret) end)
    assert_receive {:DOWN, ^ref, :process, _, :normal}
    Process.sleep(150)
    :erlang.resume_process(guard)
    assert [%{trace_seq: 1}, %{trace_seq: 2}] = batch(lease)
    assert stopped(lease, :event_limit).accepted == 2
  end

  test "a writer that never acknowledges cannot keep capture open", %{target: target} do
    lease = arm(target)
    call(target)
    assert_receive {Backend, _, {:batch, _, [_]}}
    assert stopped(lease, :sink_backpressure).unknown_loss
  end

  test "a writer can reject a batch before the deadline", %{target: target} do
    %{run: run} = lease = arm(target)
    call(target)
    assert_receive {Backend, ^run, {:batch, ref, [_]}}
    Backend.ack(run, ref, :byte_limit)
    assert stopped(lease, :byte_limit).unknown_loss
  end

  test "the 101st candidate inside 100 ms stops a credited producer", %{target: target} do
    lease = arm(target)

    for _ <- 1..6 do
      call(target, fn -> TraceTarget.recurse(15, @secret) end)
      assert length(batch(lease)) == 16
    end

    call(target, fn -> TraceTarget.recurse(4, @secret) end)
    assert length(batch(lease)) == 4
    assert stopped(lease, :rate_limit).accepted == 100
  end

  test "the watchdog trips even with a stalled collector", %{target: target} do
    lease = arm(target)
    assert {:message_queue_data, :on_heap} = Process.info(lease.collector, :message_queue_data)

    assert {:max_heap_size, %{size: 262_144, kill: true, error_logger: false}} =
             Process.info(lease.collector, :max_heap_size)

    :erlang.suspend_process(lease.collector)
    call(target, fn -> TraceTarget.recurse(255, @secret) end)
    result = stopped(lease, :mailbox_pressure)
    assert result.peak_mailbox >= 256
    assert result.unknown_loss
  end

  test "no fifth outstanding batch", %{target: target} do
    lease = arm(target)
    call(target, fn -> TraceTarget.recurse(80, @secret) end)
    assert stopped(lease, :sink_backpressure).accepted == 64

    for _ <- 1..4 do
      assert_receive {Backend, _, {:batch, _, entries}}
      assert length(entries) == 16
    end

    refute_received {Backend, _, {:batch, _, _}}
  end

  test "unexpected collector traffic is discarded without formatting", %{target: target} do
    lease = arm(target)
    send(lease.collector, {:trace_ts, target, :call, {TraceTarget, :fail, [@secret]}, 0})
    assert stopped(lease, :protocol_error).unknown_loss
    refute_received {Backend, _, {:batch, _, _}}
  end

  test "the heap fuse kills an oversized pre-arm mailbox without logging the payload", %{
    target: target
  } do
    lease = reserve(target)
    send(lease.collector, List.duplicate(@secret, 160_000))
    :erlang.garbage_collect(lease.collector)
    assert stopped(lease, :collector_down).unknown_loss
  end

  test "a lost local pattern aborts without reinstallation", %{target: target} do
    %{session: {:goodbase_runtime, session}} = lease = arm(target)
    :trace.function(session, @mfa, false, [:local])
    assert stopped(lease, :code_changed).unknown_loss
  end

  test "monitored failures destroy owned settings", %{target: target} do
    writer = worker(&TraceTarget.loop/0)
    lease = arm(target, writer: writer)
    Process.exit(writer, :kill)
    assert stopped(lease, :writer_down).unknown_loss
    lease = arm(target)
    Process.exit(lease.collector, :kill)
    assert stopped(lease, :collector_down).unknown_loss
    lease = arm(target)
    Process.exit(target, {:shutdown, @secret})
    assert stopped(lease, :target_exit).unknown_loss
  end

  test "coordinator death triggers independent teardown", %{target: target} do
    parent = self()

    owner =
      worker(fn ->
        lease = arm(target, writer: parent)
        send(parent, {:lease, lease})
        TraceTarget.loop()
      end)

    assert_receive {:lease, %{run: {guard, _}, session: {:goodbase_runtime, session}}}
    ref = Process.monitor(guard)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^guard, :normal}
    refute :trace.session_destroy(session)
    call(target)
  end

  test "foreign legacy and dynamic sessions survive success, failed readback and guard death", %{
    target: target
  } do
    foreign = :trace.session_create(:foreign, self(), [])
    :trace.function(foreign, @mfa, true, [:local])
    :trace.process(foreign, target, true, [:call, :arity])
    :erlang.trace_pattern(@mfa, true, [:local])
    :erlang.trace(target, true, [:call, :arity])

    try do
      sentinel(target, foreign)
      lease = arm(target)
      sentinel(target, foreign)
      Backend.stop(lease.run)
      assert [_] = batch(lease)
      stopped(lease, :requested)
      sentinel(target, foreign)

      %{session: {:goodbase_runtime, handle}} = lease = reserve(target)
      :trace.process(handle, target, true, [:procs])
      Backend.arm(lease.run)
      stopped(lease, :tracer_conflict)
      sentinel(target, foreign)

      %{run: {guard, _}, monitor: ref} = lease = arm(target)
      Process.exit(guard, :kill)
      assert_receive {:DOWN, ^ref, :process, ^guard, :killed}
      assert Backend.destroy(lease.session) == :confirmed
      assert Backend.destroy(lease.session) == :confirmed
      sentinel(target, foreign)
    after
      :erlang.trace(target, false, [:call, :arity])
      :erlang.trace_pattern(@mfa, false, [:local])
      :trace.session_destroy(foreign)
    end
  end

  defp sentinel(target, foreign) do
    assert :trace.info(foreign, @mfa, :traced) == {:traced, :local}
    assert :erlang.trace_info(@mfa, :traced) == {:traced, :local}
    assert :trace.info(foreign, target, :flags) == {:flags, [:arity, :call]}
    assert :erlang.trace_info(target, :flags) == {:flags, [:arity, :call]}
    call(target)
    assert_receive {:trace, ^target, :call, @mfa}
    assert_receive {:trace, ^target, :call, @mfa}
  end

  test "hot loop trips pressure and stays responsive", %{target: target} do
    %{run: run} = lease = arm(target, mfas: [{TraceTarget, :hot, 0}])
    before = System.monotonic_time(:millisecond)
    send(target, {self(), &TraceTarget.hot/0})
    assert_receive {Backend, ^run, {:stopped, result}}, 500
    assert System.monotonic_time(:millisecond) - before <= 500
    assert result.reason in [:mailbox_pressure, :sink_backpressure, :rate_limit]
    assert result.cleanup == :confirmed and result.unknown_loss
    assert result.accepted <= lease.plan.max_events
    send(target, :halt)
    assert_receive :done
    call(target)
  end
end
