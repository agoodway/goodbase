defmodule GoodBase.Runtime.Tracing.Manager.Run do
  @moduledoc false
  alias GoodBase.Runtime.Tracing.Backend
  alias GoodBase.Runtime.Tracing.Manager.{Projection, Writer}

  @doc "Starts setup under the command and lease deadlines, deferring the caller’s reply until arming or failure."
  @spec start(map(), map(), map(), pid(), integer(), GenServer.from()) :: map() | tuple()
  def start(config, record, lease, target, command, from) do
    duration = record.header["duration_ms"]

    requested =
      System.monotonic_time() + System.convert_time_unit(duration, :millisecond, :native)

    expires =
      lease.origin_native + System.convert_time_unit(lease.expires_us, :microsecond, :native)

    deadline = min(requested, expires)
    writer = Writer.start(config, lease, record.defs)

    plan = %{
      target: target,
      deadline: deadline,
      writer: writer.pid,
      max_events: record.header["effective_max_events"],
      definitions: Map.new(record.defs, &{&1.mfa, &1.md5})
    }

    run = %{
      record: record,
      backend: config.backend,
      sink: config.sink,
      lease: lease,
      writer: writer,
      target: target,
      deadline: deadline,
      command: command,
      guard: nil,
      guard_ref: nil,
      session: nil,
      collector: nil,
      watcher: watch(target),
      armed: nil,
      state: "starting",
      starts: [from],
      stops: [],
      timers: [],
      close_us: nil
    }

    if deadline > System.monotonic_time() and remaining(run) > 0 do
      launch(run, plan)
    else
      fail(run, :observation_closed)
    end
  end

  defp launch(run, plan) do
    case run.backend.start(plan) do
      {:ok, guard, ref} ->
        send(run.writer.pid, {:begin, guard})

        %{run | guard: guard, guard_ref: ref}
        |> timer(:setup, remaining(run))
        |> timer(
          :deadline,
          System.convert_time_unit(run.deadline - System.monotonic_time(), :native, :millisecond) +
            1
        )

      {:error, reason} ->
        fail(run, reason)
    end
  end

  defp watch(target) do
    :erlang.spawn_opt(
      fn ->
        ref = Process.monitor(target)

        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        end
      end,
      [:link, :monitor, max_heap_size: %{size: 65_536, kill: true, error_logger: false}]
    )
  end

  defp timer(run, message, ms) do
    ref = Process.send_after(self(), {run.lease.token, message}, max(0, ms))
    %{run | timers: [ref | run.timers]}
  end

  defp remaining(run), do: run.command - System.monotonic_time(:millisecond)

  @doc "Requests shutdown once and schedules forced cleanup if the guard fails to finish."
  @spec stop(map(), atom()) :: map()
  def stop(%{state: "stopping"} = run, _), do: run

  def stop(run, reason) do
    run.backend.stop(run.guard, reason)
    timer(%{run | state: "stopping"}, :force, 220)
  end

  @doc "Applies a run message and returns the updated run or `{:done, cleanup}` after finalization."
  @spec handle(map(), term()) :: map() | tuple()
  def handle(%{guard: guard} = run, {Backend, guard, {:escrow, session, collector}}) do
    run = %{run | session: session, collector: Process.monitor(collector)}
    if run.state == "starting", do: activate(run), else: run
  end

  def handle(%{guard: guard} = run, {Backend, guard, {:armed, time}}) do
    run = %{run | armed: time}

    if remaining(run) > 0 and run.state == "starting" do
      active = %{run | state: "active", starts: []}
      reply(run.starts, {:ok, Projection.live(active)})
      active
    else
      stop(run, :deadline)
    end
  end

  def handle(%{guard: guard} = run, {Backend, guard, {:stopped, result}}),
    do: finalize(run, result)

  def handle(%{lease: %{token: token}} = run, {:observation_closing, token, close, _}),
    do: stop(%{run | close_us: close}, :observation_closed)

  def handle(%{lease: %{token: token}} = run, {:observation_interrupted, token}),
    do: stop(run, :recorder_reset)

  def handle(%{lease: %{token: token}, state: "starting"} = run, {token, :arm}) do
    if remaining(run) > 0 and System.monotonic_time() < run.deadline do
      run.backend.arm(run.guard)
      run
    else
      stop(run, :deadline)
    end
  end

  def handle(%{lease: %{token: token}} = run, {token, :setup}) when run.state == "starting",
    do: stop(run, :deadline)

  def handle(%{lease: %{token: token}} = run, {token, :deadline}), do: stop(run, :deadline)

  def handle(%{lease: %{token: token}} = run, {token, :force}) do
    Process.exit(elem(run.guard, 0), :kill)
    fail(run, :owner_down)
  end

  def handle(%{record: %{id: id}} = run, {:stop_timeout, id, from}) do
    if from in run.stops, do: GenServer.reply(from, :ok)
    %{run | stops: List.delete(run.stops, from)}
  end

  def handle(%{guard_ref: ref} = run, {:DOWN, ref, :process, _, _}), do: fail(run, :owner_down)

  def handle(run, {:DOWN, ref, :process, _, _}) do
    if ref in [run.collector, run.writer.monitor, elem(run.watcher, 1)],
      do: timer(run, :force, 220),
      else: run
  end

  def handle(run, _), do: run

  defp activate(run) do
    now = Writer.now(run.lease)

    cond do
      remaining(run) <= 0 or System.monotonic_time() >= run.deadline -> stop(run, :deadline)
      not Process.alive?(run.target) -> stop(run, :owner_down)
      true -> authorize_arm(run, now)
    end
  end

  defp authorize_arm(run, now) do
    result = bounded(fn -> run.sink.activate(run.lease, now) end, min(100, remaining(run)))

    cond do
      result in [{:error, :fenced}, {:error, :observation_closed}, {:error, :lease_expired}] ->
        stop(run, :observation_closed)

      result != :ok ->
        stop(run, :recorder_reset)

      remaining(run) <= 0 ->
        stop(run, :deadline)

      true ->
        send(self(), {run.lease.token, :arm})
        run
    end
  end

  defp fail(run, reason) do
    cleanup = if run.session, do: :cleanup_unconfirmed, else: :confirmed

    finalize(run, %{
      reason: reason,
      cleanup: cleanup,
      armed: run.armed,
      cutoff: nil,
      disarmed: nil,
      accepted: nil,
      last_verified: nil,
      peak_mailbox: nil,
      unknown_loss: true
    })
  end

  defp finalize(run, result) do
    result = cleanup(run, result)
    retire(run)

    result =
      if result.reason == :event_limit and run.record.header["max_events"] > Writer.capacity(),
        do: %{result | reason: :byte_limit},
        else: result

    reconcile(run, result)
    response = bounded(fn -> finish(run, result) end, 100)

    receipt =
      case response do
        {:ok, _} -> {:existing, run.record.id}
        _ -> {:error, :observation_sink_unavailable}
      end

    reply(run.starts, receipt)
    reply(run.stops, :ok)
    {:done, result.cleanup}
  end

  defp finish(run, result) do
    terminal = Projection.terminal(run, cutoff(run, result))

    case run.sink.finish(run.lease, terminal) do
      {:error, {:closing, close}} when close < terminal.cutoff_us ->
        finish(%{run | close_us: close}, result)

      {:error, :busy} ->
        Process.sleep(1)
        reconcile(run, result)
        finish(run, result)

      {:ok, %{state: :interrupted}} = reply when is_integer(terminal.disarmed_us) ->
        run.sink.disarmed(run.lease, terminal.disarmed_us)
        reply

      reply ->
        reply
    end
  end

  defp reconcile(run, %{unknown_loss: true, armed: armed}) when not is_nil(armed) do
    lease = run.lease

    ctx = %{
      principal: elem(run.record.key, 0),
      epoch: lease.epoch,
      runtime_id: lease.runtime_id,
      deadline_us: Writer.now(lease) + 50_000
    }

    case bounded(fn -> prefix(run, ctx, nil, %{}, 3) end, 50) do
      {:ok, counts} -> update_counts(run, counts)
      _ -> :ok
    end
  end

  defp reconcile(_, _), do: :ok

  defp prefix(run, ctx, cursor, seen, pages) when pages > 0 do
    lease = run.lease
    query = %{cursor: cursor, limit: 100}

    with {:ok, page} <- run.sink.read(ctx, lease.observation_id, lease.trace_id, query),
         true <- Jason.decode!(page.header) == run.record.header do
      seen =
        Enum.reduce(page.events, seen, fn %{"attrs" => attrs}, acc ->
          true = attrs["trace_id"] == lease.trace_id
          Map.put_new(acc, attrs["trace_seq"], attrs["definition_id"])
        end)

      if page.next_cursor,
        do: prefix(run, ctx, page.next_cursor, seen, pages - 1),
        else: {:ok, Enum.frequencies(Map.values(seen))}
    end
  end

  defp prefix(_, _, _, _, _), do: :error

  defp update_counts(run, counts) do
    Enum.each(Enum.with_index(run.record.defs, 1), fn {d, i} ->
      n = Map.get(counts, d.public["id"], 0)
      if n > :atomics.get(run.writer.counts, i), do: :atomics.put(run.writer.counts, i, n)
    end)
  end

  defp cutoff(%{close_us: close, lease: lease}, %{cutoff: cutoff} = result)
       when is_integer(close) and is_integer(cutoff) do
    bound = lease.origin_native + System.convert_time_unit(close, :microsecond, :native)
    %{result | cutoff: min(bound, cutoff)}
  end

  defp cutoff(_, result), do: result

  defp cleanup(_, %{cleanup: :confirmed} = result), do: result

  defp cleanup(run, result) do
    case destroy(run, System.monotonic_time(:millisecond) + 250) do
      :confirmed ->
        %{result | cleanup: :confirmed, disarmed: System.monotonic_time()}

      _ ->
        %{
          result
          | reason: :cleanup_unconfirmed,
            cleanup: :cleanup_unconfirmed,
            unknown_loss: true
        }
    end
  end

  defp destroy(run, until_ms) do
    remaining = until_ms - System.monotonic_time(:millisecond)

    if remaining > 0 do
      case bounded(fn -> run.backend.destroy(run.session) end, remaining) do
        :confirmed ->
          :confirmed

        _ ->
          Process.sleep(10)
          destroy(run, until_ms)
      end
    end
  end

  defp bounded(fun, timeout) do
    {pid, ref} =
      spawn_monitor(fn ->
        result =
          try do
            fun.()
          catch
            _, _ -> :error
          end

        exit({:result, result})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:result, result}} -> result
      {:DOWN, ^ref, :process, ^pid, _} -> :error
    after
      max(0, timeout) ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        :error
    end
  end

  defp retire(run) do
    {watcher, watch_ref} = run.watcher

    for ref <- [run.guard_ref, watch_ref, run.writer.monitor, run.collector],
        is_reference(ref),
        do: Process.demonitor(ref, [:flush])

    Enum.each(run.timers, &Process.cancel_timer/1)
    Process.exit(watcher, :kill)
    Process.exit(run.writer.pid, :kill)
  end

  defp reply(callers, result), do: Enum.each(callers, &GenServer.reply(&1, result))
end
