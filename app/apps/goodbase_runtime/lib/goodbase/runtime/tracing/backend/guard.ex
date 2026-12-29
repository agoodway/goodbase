defmodule GoodBase.Runtime.Tracing.Backend.Guard do
  @moduledoc false

  alias GoodBase.Runtime.Tracing.Backend
  alias GoodBase.Runtime.Tracing.Backend.Collector
  alias GoodBase.Runtime.Tracing.Backend.Counters
  alias GoodBase.Runtime.Tracing.Backend.Session

  @interval System.convert_time_unit(100, :millisecond, :native)
  @clean [:requested, :deadline, :observation_closed]

  @doc "Runs one trace in a dedicated guard process and reports capture and cleanup results to the owner."
  @spec run(pid(), reference(), Backend.plan()) :: :ok
  def run(owner, token, plan) do
    Process.flag(:trap_exit, true)
    run = {self(), token}
    counters = Counters.new(plan.deadline)
    collector = Collector.start_link(run, plan, counters)
    watcher = watch_target(plan.target)

    state = %{
      owner: owner,
      run: run,
      token: token,
      plan: plan,
      collector: collector,
      watcher: watcher,
      counters: counters,
      monitors: %{
        Process.monitor(owner) => :owner_down,
        Process.monitor(plan.writer) => :writer_down
      },
      session: nil,
      phase: :starting,
      pending: %{},
      armed: nil,
      verified: nil,
      reason: nil,
      drain_deadline: :infinity,
      peak: 0
    }

    try do
      start_session(state)
    after
      Process.exit(watcher, :kill)
      Process.exit(collector, :kill)
    end
  end

  defp watch_target(target) do
    :erlang.spawn_opt(
      fn ->
        ref = Process.monitor(target)

        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        end
      end,
      [:link, max_heap_size: %{size: 65_536, kill: true, error_logger: false}]
    )
  end

  defp start_session(%{collector: collector} = state) do
    case Session.create(collector) do
      {:ok, session} ->
        supervise(%{state | session: session})

      {:error, reason} ->
        report(state, reason, :confirmed, nil, true)
    end
  end

  defp supervise(state) do
    publish(state, {:escrow, state.session, state.collector})
    {last, reason, loss} = loop(state)
    cleanup = Session.destroy(state.session)
    disarmed = if cleanup == :confirmed, do: System.monotonic_time()
    Process.exit(state.collector, :kill)
    {reason, loss} = settle(last, reason, loss)
    report(last, reason, cleanup, disarmed, loss)
  catch
    _, _ ->
      cleanup = Session.destroy(state.session)
      Process.exit(state.collector, :kill)
      report(state, :protocol_error, cleanup, nil, true)
  end

  defp loop(state) do
    size = mailbox(state.collector)
    state = %{state | peak: max(state.peak, size)}

    case step(state, size) do
      {:continue, next} ->
        loop(next)

      {:finish, reason} ->
        cutoff = min(Counters.cutoff(state.counters), System.monotonic_time())
        Counters.set_cutoff(state.counters, cutoff)
        {state, reason, true}

      :drained ->
        {state, state.reason, false}
    end
  end

  defp step(state, size) do
    now = System.monotonic_time()

    cond do
      size >= 256 -> {:finish, :mailbox_pressure}
      overdue?(state.pending, now) -> {:finish, :sink_backpressure}
      now >= state.drain_deadline -> {:finish, :drain_timeout}
      true -> advance(state, now)
    end
  catch
    :throw, reason when reason in [:target_exit, :code_changed] -> {:finish, reason}
    _, _ -> tracer_failure(state)
  end

  defp advance(state, now) do
    cond do
      not Process.alive?(state.collector) -> wait(state, now)
      state.reason == nil and now >= state.plan.deadline -> stop(state, :deadline)
      state.phase == :active and now - state.verified >= @interval -> verify(state, now)
      true -> wait(state, now)
    end
  end

  # The VM clears trace flags when the collector exits. Its result or exit signal is in the mailbox.
  defp tracer_failure(state) do
    if Process.alive?(state.collector),
      do: {:finish, :tracer_conflict},
      else: {:continue, state}
  end

  defp mailbox(collector) do
    case Process.info(collector, :message_queue_len) do
      {:message_queue_len, size} -> size
      nil -> 0
    end
  end

  defp verify(state, now) do
    Session.verify!(state.session, state.plan, state.collector)
    {:continue, %{state | verified: now}}
  end

  defp wait(%{token: token, collector: collector, plan: %{target: target}} = state, now) do
    limit = if state.reason, do: state.drain_deadline, else: state.plan.deadline
    timeout = min(10, remaining_ms(limit, now))

    receive do
      {^token, message} ->
        handle(message, state)

      {:trace_delivered, ^target, ref} when state.phase == {:waiting, ref} ->
        send(collector, {token, :drain})
        {:continue, %{state | phase: :draining}}

      {:DOWN, ref, :process, _, _} when is_map_key(state.monitors, ref) ->
        {:finish, Map.fetch!(state.monitors, ref)}

      {:EXIT, watcher, _} when watcher == state.watcher ->
        {:finish, :target_exit}

      {:EXIT, ^collector, _} ->
        {:finish, :collector_down}

      _ ->
        {:finish, :protocol_error}
    after
      timeout -> {:continue, state}
    end
  end

  defp handle(:arm, %{phase: :starting} = state) do
    case Session.install(state.session, state.plan, state.collector) do
      :ok -> finish_setup(state)
      {:error, reason} -> {:finish, reason}
    end
  end

  defp handle({:stop, reason}, state), do: stop(state, reason)

  defp handle({:batch, entries}, state) when map_size(state.pending) < 4 do
    ref = make_ref()
    send(state.plan.writer, {Backend, state.run, {:batch, ref, entries}})
    pending = Map.put(state.pending, ref, System.monotonic_time() + @interval)
    {:continue, %{state | pending: pending}}
  end

  defp handle({:ack, ref, :ok}, state) when is_map_key(state.pending, ref) do
    send(state.collector, {state.token, :credit})
    {:continue, %{state | pending: Map.delete(state.pending, ref)}}
  end

  defp handle({:ack, ref, failure}, state) when is_map_key(state.pending, ref),
    do: {:finish, failure}

  defp handle({:finished, :drained}, %{phase: :draining}), do: :drained
  defp handle({:finished, reason}, _), do: {:finish, reason}
  defp handle(_, _), do: {:finish, :protocol_error}

  defp finish_setup(%{token: token} = state) do
    receive do
      {^token, {:stop, reason}} -> {:finish, reason}
    after
      0 -> open(state)
    end
  end

  defp open(state) do
    now = System.monotonic_time()

    cond do
      now >= state.plan.deadline ->
        {:finish, :deadline}

      not Process.alive?(state.plan.target) ->
        {:finish, :target_exit}

      not Process.alive?(state.owner) ->
        {:finish, :owner_down}

      not Process.alive?(state.plan.writer) ->
        {:finish, :writer_down}

      not Process.alive?(state.collector) ->
        {:finish, :collector_down}

      true ->
        send(state.collector, {state.token, :open, now})
        publish(state, {:armed, now})
        {:continue, %{state | phase: :active, armed: now, verified: now}}
    end
  end

  defp stop(%{reason: reason} = state, next) when reason != nil and next in @clean,
    do: {:continue, state}

  defp stop(%{phase: :active} = state, reason) when reason in @clean do
    now = System.monotonic_time()
    cutoff = min(now, state.plan.deadline)
    Counters.set_cutoff(state.counters, cutoff)
    Session.verify!(state.session, state.plan, state.collector)
    ref = Session.disable!(state.session, state.plan.target)

    {:continue,
     %{
       state
       | phase: {:waiting, ref},
         reason: reason,
         verified: now,
         drain_deadline: now + @interval
     }}
  end

  defp stop(_, reason), do: {:finish, reason}

  defp settle(%{pending: pending}, reason, loss)
       when map_size(pending) == 0 or
              reason in [:sink_backpressure, :writer_down, :recorder_reset, :byte_limit],
       do: {reason, loss}

  defp settle(%{token: token, pending: pending} = state, reason, loss) do
    deadline = Enum.min(Map.values(pending))

    receive do
      {^token, {:ack, ref, :ok}} when is_map_key(pending, ref) ->
        settle(%{state | pending: Map.delete(pending, ref)}, reason, loss)

      {^token, {:ack, ref, failure}} when is_map_key(pending, ref) ->
        {failure, true}

      {:DOWN, ref, :process, _, _} when is_map_key(state.monitors, ref) ->
        {Map.fetch!(state.monitors, ref), true}
    after
      remaining_ms(deadline, System.monotonic_time()) ->
        {if(loss, do: reason, else: :sink_backpressure), true}
    end
  end

  defp overdue?(pending, now), do: Enum.any?(pending, fn {_, deadline} -> now >= deadline end)

  defp remaining_ms(deadline, now),
    do: max(0, 1 + System.convert_time_unit(deadline - now, :native, :millisecond))

  defp report(state, reason, cleanup, disarmed, loss) do
    cutoff = min(Counters.cutoff(state.counters), disarmed || System.monotonic_time())

    result = %{
      reason: if(cleanup == :confirmed, do: reason, else: :cleanup_unconfirmed),
      cleanup: cleanup,
      unknown_loss: loss or cleanup != :confirmed,
      armed: state.armed,
      cutoff: if(state.armed, do: cutoff),
      disarmed: disarmed,
      last_verified: state.verified,
      accepted: Counters.accepted(state.counters),
      peak_mailbox: max(state.peak, Counters.peak(state.counters))
    }

    publish(state, {:stopped, result})
  end

  defp publish(state, message) do
    send(state.owner, {Backend, state.run, message})
    :ok
  end
end
