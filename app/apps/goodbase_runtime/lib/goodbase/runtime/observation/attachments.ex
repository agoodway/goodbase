defmodule GoodBase.Runtime.Observation.Attachments do
  @moduledoc """
  Private lease owner for one recorder generation. Start after Store with
  trace_sink: __MODULE__. Supply a local target?(view_id, process_id) check
  against the monitored binding, including process-only targets for windows.
  This check must not call Cuts. Authorization precedes the Lease API.

  CUT calls prepare_close before taking the explicit stop checkpoint, then
  closing with the winning B,D (also for TTL). Read contamination before
  binding the revision. Reset invalidates the generation until restart.
  """

  use GenServer

  alias GoodBase.Runtime.Observation.Attachments.{Credits, Pages, Run}
  alias GoodBase.Runtime.Observation.{Cuts, Lease, Store}
  alias GoodBase.Runtime.Observation.Store.TraceSink

  @behaviour Lease
  @behaviour TraceSink

  @doc "Start once per Store epoch with a trusted target? callback."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl TraceSink
  defdelegate admit(ref, row), to: Credits
  @impl TraceSink
  defdelegate fence(ref, row, now), to: Credits
  @impl TraceSink
  defdelegate acknowledge(ref, result), to: Credits

  @impl Lease
  def reserve(ctx, %{observation_id: id} = request) do
    expires = System.monotonic_time(:millisecond) + 1000

    with {:ok, session} <- authorized(ctx, id),
         :ok <- Run.validate(request) do
      call(ctx.epoch, {:reserve, session, request, principal(ctx), ctx.deadline_us, expires})
    end
  end

  def reserve(_, _), do: {:error, :fenced}

  @impl Lease
  def activate(lease, at), do: call(lease.epoch, {:lease, lease, {:activate, at}})

  @impl Lease
  def append(lease, points, deadline) when length(points) in 1..16 and is_integer(deadline) do
    now = elapsed(lease.origin_native)
    left = min(100_000, deadline - now)

    if left > 0 do
      call(
        lease.epoch,
        {:lease, lease, {:append, points, now + left}},
        div(left + 999, 1000)
      )
    else
      {:error, :sink_backpressure}
    end
  end

  def append(_, _, _), do: {:error, :fenced}

  @impl Lease
  def finish(lease, terminal), do: call(lease.epoch, {:lease, lease, {:finish, terminal}})

  @doc "Confirm late cleanup without rewriting an interrupted terminal or a sealed cut."
  @spec disarmed(Lease.t(), non_neg_integer()) :: :ok | Lease.error()
  def disarmed(lease, at), do: call(lease.epoch, {:lease, lease, {:disarmed, at}})

  @doc "Reconcile the committed prefix in trace sequence order, including evicted points."
  @spec committed(Lease.t()) :: {:ok, [Lease.ack()]} | Lease.error()
  def committed(lease), do: call(lease.epoch, {:lease, lease, :committed})

  @impl Lease
  def read(ctx, id, trace, %{cursor: cursor, limit: limit})
      when limit in 1..100 and (is_binary(cursor) or is_nil(cursor)),
      do: page(ctx, id, trace, cursor, limit)

  def read(_, _, _, _), do: {:error, :not_found}

  @doc "Start a fresh traversal at the first retained Store sequence after history_evicted."
  @spec resume(map(), binary(), binary(), pos_integer(), 1..100) ::
          {:ok, map()} | Lease.error() | {:error, {:history_evicted, pos_integer()}}
  def resume(ctx, id, trace, first, limit)
      when is_integer(first) and first > 0 and limit in 1..100,
      do: page(ctx, id, trace, {:resume, first}, limit)

  defp page(ctx, id, trace, cursor, limit) do
    with {:ok, _} <- authorized(ctx, id),
         {:ok, page, acks} <- call(ctx.epoch, {:read, principal(ctx), id, trace, cursor, limit}),
         {:ok, result} <- Pages.fetch(page, acks, ctx, trace),
         :ok <- call(ctx.epoch, {:check, trace, ctx.deadline_us}) do
      {:ok, result}
    end
  end

  defp principal(ctx), do: :crypto.hash(:sha256, ctx.principal)

  defp authorized(ctx, id) do
    case Cuts.get(ctx, id) do
      {:ok, session} -> {:ok, session}
      {:error, :recorder_restarted} = error -> error
      {:error, :observation_expired_or_unknown} -> {:error, :not_found}
      _ -> {:error, :busy}
    end
  catch
    :exit, _ -> {:error, :observation_sink_unavailable}
  end

  @doc "Fence admission before Store.close captures the explicit stop checkpoint."
  @spec prepare_close(binary(), binary()) :: :ok | Lease.error()
  def prepare_close(epoch, id), do: call(epoch, {:prepare, id})

  @doc "Publish the winning epoch-relative close and seal to the lease owner."
  @spec closing(binary(), binary(), non_neg_integer(), non_neg_integer()) :: :ok | Lease.error()
  def closing(epoch, id, close, seal)
      when is_integer(close) and is_integer(seal) and seal >= close,
      do: call(epoch, {:closing, id, close, seal})

  @doc "Return aggregate timing coverage for a half-open interval without disclosing trace identity."
  @spec contamination(binary(), non_neg_integer(), non_neg_integer()) ::
          :clear | :active | :unknown
  def contamination(epoch, start, stop) do
    case call(epoch, {:trace, start, stop}) do
      value when value in [:clear, :active] -> value
      _ -> :unknown
    end
  end

  @doc "Interrupt outstanding leases and invalidate this recorder generation."
  @spec reset(binary()) :: :ok | Lease.error()
  def reset(epoch), do: call(epoch, :reset)

  defp call(epoch, request, timeout \\ 1000) do
    GenServer.call(__MODULE__, {epoch, request}, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :sink_backpressure}
    :exit, _ -> {:error, :observation_sink_unavailable}
  end

  defp elapsed(origin),
    do: System.convert_time_unit(System.monotonic_time() - origin, :native, :microsecond)

  @impl GenServer
  def init(opts) do
    case Store.ingress() do
      {:ok, %{sink: __MODULE__} = handle} ->
        Credits.new()
        writer = Process.monitor(:ets.info(handle.slots, :owner))
        clock = Keyword.get(opts, :now_us, fn -> elapsed(handle.origin_native) end)

        state = %{
          handle: handle,
          epoch: handle.epoch,
          writer: writer,
          clock: clock,
          target?: Keyword.fetch!(opts, :target?),
          secret: :crypto.strong_rand_bytes(32),
          runs: %{},
          closed: %{},
          forgotten_through: 0,
          unknown: inherited_uncertainty(opts[:fence]),
          finalize_us: Keyword.get(opts, :finalize_us, 0)
        }

        Process.send_after(self(), :sweep, 1000)
        {:ok, state}

      _ ->
        {:stop, :observation_sink_unavailable}
    end
  end

  defp inherited_uncertainty(nil), do: nil
  defp inherited_uncertainty(fence), do: if(:atomics.get(fence, 1) != 0, do: 0)

  @impl GenServer
  def format_status(status), do: Map.merge(status, %{state: :redacted, message: :redacted})

  @impl GenServer
  def handle_call({epoch, request}, from, state) do
    if is_binary(epoch) and epoch == state.epoch and
         :ets.info(state.handle.slots, :owner) != :undefined do
      now = state.clock.()
      {reply, next} = dispatch(request, from, sweep(state, now), now)
      if reply == :wait, do: {:noreply, next}, else: {:reply, reply, next}
    else
      {:reply, {:error, :recorder_restarted}, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _, _}, %{writer: ref} = state),
    do: {:noreply, invalidate(state)}

  def handle_info({:DOWN, _, :process, _, _}, state), do: {:noreply, sweep(state, state.clock.())}
  def handle_info(:reconcile, state), do: {:noreply, sweep(state, state.clock.())}

  def handle_info(:sweep, state) do
    Process.send_after(self(), :sweep, 1000)
    {:noreply, sweep(state, state.clock.())}
  end

  defp dispatch(:reset, _, state, _), do: {:ok, invalidate(state)}

  defp dispatch({:prepare, id}, _, state, now) do
    if Map.has_key?(state.closed, id) do
      {:ok, state}
    else
      case Enum.find(
             Map.values(state.runs),
             &(&1.lease.observation_id == id and is_nil(&1.terminal))
           ) do
        %{seal: seal, close: close} when seal > close ->
          Credits.close(id, now, min(now + seal - close, seal))

        _ ->
          Credits.block(id)
      end

      until =
        Enum.reduce(state.runs, now + 1_000_000, fn
          {_, %{lease: %{observation_id: ^id} = lease}}, acc -> max(acc, lease.expires_us)
          _, acc -> acc
        end)

      {:ok, put_in(state.closed[id], until)}
    end
  end

  defp dispatch({:closing, id, close, seal}, _, state, now) do
    runs =
      Map.new(state.runs, fn
        {key, %{lease: %{observation_id: ^id}} = run} when close <= run.close ->
          Credits.close(id, close, seal)

          if is_nil(run.terminal),
            do: send(run.owner, {:observation_closing, run.lease.token, close, seal})

          wake(seal - now)
          {key, %{run | close: close, seal: seal}}

        pair ->
          pair
      end)

    next = %{state | runs: runs, closed: Map.put(state.closed, id, max(seal, now) + 1_000_000)}
    {:ok, sweep(next, now)}
  end

  defp dispatch({:trace, start, stop}, _, state, _) do
    coverage =
      Enum.reduce(state.runs, :clear, fn {_, run}, acc -> overlap(run, start, stop, acc) end)

    lost = start < state.forgotten_through or (state.unknown != nil and state.unknown < stop)
    result = if lost, do: :unknown, else: coverage
    {result, state}
  end

  defp dispatch({:reserve, session, req, principal, deadline, expires}, _, state, now) do
    with :ok <- admission(state, session, req, now, deadline),
         true <- System.monotonic_time(:millisecond) < expires do
      run = Run.new(state.handle, session, req, principal, now)
      wake(min(run.seal, run.lease.expires_us + state.finalize_us) - state.clock.())
      {{:ok, run.lease}, put_in(state.runs[run.trace_id], run)}
    else
      false ->
        {{:error, :lease_expired}, state}

      error ->
        {error, state}
    end
  end

  defp dispatch({:lease, lease, action}, from, state, now) do
    case state.runs[lease.trace_id] do
      %{lease: ^lease} = run ->
        {reply, next} = operate(action, run, state, from, now)
        {reply, put_in(state.runs[run.trace_id], next)}

      _ ->
        {{:error, :fenced}, state}
    end
  end

  defp dispatch({:read, principal, id, trace, cursor, limit}, _, state, now) do
    case state.runs[trace] do
      %{principal: ^principal, lease: %{observation_id: ^id}} = run ->
        {Pages.snapshot(run, state.secret, cursor, limit, now), state}

      _ ->
        {{:error, :not_found}, state}
    end
  end

  defp dispatch({:check, trace, deadline}, _, state, now) do
    if now < deadline and Map.has_key?(state.runs, trace),
      do: {:ok, state},
      else: {{:error, :not_found}, state}
  end

  defp admission(state, session, req, now, deadline) do
    id = req.observation_id
    runs = Map.values(state.runs)

    cond do
      session.cut.state != :open or Map.has_key?(state.closed, id) ->
        {:error, :observation_closed}

      now >= deadline or now + req.duration_ms * 1000 > session.expires_us ->
        {:error, :lease_expired}

      full?(runs, id) ->
        {:error, :busy}

      not compatible?(session.cut.selector, req.view_id) or not target?(state, req) ->
        {:error, :target_mismatch}

      true ->
        :ok
    end
  end

  defp full?(runs, id) do
    length(runs) >= 64 or Enum.count(runs, &(&1.lease.observation_id == id)) >= 8 or
      Enum.any?(runs, &(is_nil(&1.terminal) or map_size(&1.pending) > 0))
  end

  defp compatible?(:window, _), do: true
  defp compatible?(%{view_id: id}, view), do: id == view

  defp target?(state, run) do
    state.target?.(run.view_id, run.process_id) == true
  catch
    _, _ -> false
  end

  defp operate({:disarmed, at}, run, _, _, now)
       when run.terminal != nil and is_integer(run.active) and is_integer(at) and at >= run.active and
              at <= now do
    {:ok, %{run | disarmed: run.disarmed || at}}
  end

  defp operate({:disarmed, _}, run, _, _, _), do: {{:error, :fenced}, run}

  defp operate(:committed, run, _, _, _) do
    acks = for n <- 1..map_size(run.committed)//1, do: run.committed[n].ack
    {{:ok, acks}, run}
  end

  defp operate({:finish, terminal}, run, _, _, now), do: Run.finish(run, terminal, now)

  defp operate(_, run, _, _, now) when now >= run.lease.expires_us,
    do: {{:error, :lease_expired}, run}

  defp operate(_, %{terminal: t} = run, _, _, _) when t != nil, do: {{:error, :fenced}, run}

  defp operate({:activate, at}, run, state, _, now) do
    cond do
      now >= run.close or Map.has_key?(state.closed, run.lease.observation_id) ->
        {{:error, :observation_closed}, run}

      not valid_activation?(run, at, now) ->
        {{:error, :fenced}, run}

      not target?(state, run) ->
        {{:error, :target_mismatch}, run}

      state.clock.() >= run.lease.expires_us ->
        {{:error, :lease_expired}, run}

      true ->
        {:ok, %{run | active: at}}
    end
  end

  defp operate({:append, points, deadline}, run, state, from, now) do
    wake(deadline - now)
    Run.append(run, state.handle, points, deadline, now, from)
  end

  defp valid_activation?(run, at, now),
    do: is_nil(run.active) and is_integer(at) and at >= run.reserved and at <= now

  defp wake(delta), do: Process.send_after(self(), :reconcile, max(0, div(delta + 999, 1000)))

  defp sweep(state, now) do
    closed =
      Map.reject(state.closed, fn {id, deadline} ->
        if now >= deadline, do: Credits.release(id), else: false
      end)

    Enum.reduce(state.runs, %{state | closed: closed}, fn {key, run}, acc ->
      advance(acc, key, run, now)
    end)
  end

  defp advance(state, key, run, now) when now >= run.seal + 300_000_000 do
    run = Run.interrupt(run) |> Run.reconcile(now)

    unknown =
      if run.active && is_nil(run.disarmed),
        do: min(state.unknown || run.active, run.active),
        else: state.unknown

    forgotten =
      if run.active,
        do: max(state.forgotten_through, run.disarmed || 0),
        else: state.forgotten_through

    %{state | runs: Map.delete(state.runs, key), unknown: unknown, forgotten_through: forgotten}
  end

  defp advance(state, _, run, _) when run.terminal != nil and map_size(run.pending) == 0,
    do: state

  defp advance(state, key, run, now) do
    deadline = min(run.seal, run.lease.expires_us + state.finalize_us)
    stopped = now >= deadline or not Process.alive?(run.owner)
    run = if stopped, do: Run.interrupt(run), else: run
    put_in(state.runs[key], Run.reconcile(run, now))
  end

  defp overlap(%{active: nil}, _, _, acc), do: acc
  defp overlap(%{active: at}, _, stop, acc) when at >= stop, do: acc
  defp overlap(%{terminal: nil}, _, _, acc), do: combine(acc)
  defp overlap(%{disarmed: nil}, _, _, _), do: :unknown

  defp overlap(run, start, _, acc),
    do: if(run.disarmed > start, do: combine(acc), else: acc)

  defp combine(:unknown), do: :unknown
  defp combine(_), do: :active

  defp invalidate(state) do
    for {_, run} <- state.runs do
      Run.interrupt(run)

      for {_, entry} <- run.pending do
        Credits.result(entry, true)
        Credits.release(entry.ref)
      end

      for batch <- run.batches, do: GenServer.reply(batch.from, {:error, :recorder_restarted})
    end

    :ets.delete_all_objects(Credits)
    %{state | runs: %{}, closed: %{}, epoch: nil}
  end
end
