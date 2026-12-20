defmodule GoodBase.Runtime.Observation.Cuts do
  @moduledoc """
  One session owner per enabled recorder generation. Start after STORE and
  restart together. Supply :runtime_id, :enabled (actual source families),
  and :store (writer module or map of callbacks). Opening reserves both
  deadlines with the writer. Only CUT owns and releases the reservation.
  STORE must never call CUT synchronously.

  RECORD supplies already authorized contexts, approved resolved selectors,
  retry digests and control admission. Use the default registered owner or
  pass name: nil and add :cuts (owner PID) to internal contexts. EMIT claims
  directly via ETS. The live? callback checks the bound view incarnation
  without calling the Views owner. No payload or tag belongs in a claim.
  """

  use GenServer

  alias GoodBase.Runtime.Observation.{CutContract, Revision, Schema}
  alias GoodBase.Runtime.Observation.Cuts.{Arms, Pages, Reconcile, Session}

  @behaviour CutContract

  @doc "Starts the session owner against a running store for one recorder epoch."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Returns the epoch’s ETS table for direct claims and view disconnects."
  @spec arms(GenServer.server()) :: :ets.tid()
  def arms(server \\ __MODULE__), do: GenServer.call(server, :arms)

  @doc "Claims the matching view before event staging and returns the winning observation ID."
  @impl CutContract
  def claim(request), do: Arms.claim(:ets.whereis(Arms), request)

  @doc "Attempts a claim in the supplied owner’s table, rejecting stale recorder epochs."
  @spec claim(Arms.table(), CutContract.claim()) ::
          :unmatched | {:ok, binary()} | {:error, :recorder_restarted}
  def claim(table, request), do: Arms.claim(table, request)

  @doc "Marks an unclaimed view as lost while preserving any winning claim."
  @spec target_lost(Arms.table(), binary(), binary()) :: :ok | {:error, :recorder_restarted}
  def target_lost(table, epoch, view_id), do: Arms.lost(table, epoch, view_id)

  @doc "Reuses the caller’s session on an identical keyed retry. Changed options return `:key_conflict`."
  @impl CutContract
  def open(ctx, opts) do
    with {:ok, clean} <- Session.normalize(opts), do: call(ctx, {:open, clean})
  end

  @doc "Returns the caller’s session bounds, match and coverage at the current checkpoint."
  @impl CutContract
  def get(ctx, id), do: call(ctx, {:get, id})

  @doc "Closes the session to new claims. Repeated stops preserve the first close bounds."
  @impl CutContract
  def stop(ctx, id), do: call(ctx, {:stop, id})

  @doc "Returns the sealed revision. Pass `nil` for a fresh read or a revision ID to detect eviction."
  @impl CutContract
  def sealed_cut(ctx, id, revision), do: call(ctx, {{:sealed, revision}, id})

  @doc "Pages through the caller’s observation. Keep filters and page size fixed across reads."
  @impl CutContract
  def events(ctx, id, query), do: call(ctx, {{:events, query}, id})

  @doc "Reads a page of shared history for the requested lookback in milliseconds."
  @spec recent(CutContract.context(), integer(), CutContract.query()) :: tuple()
  def recent(ctx, since_ms, query), do: call(ctx, {:recent, since_ms, query})

  @doc "Returns the current store checkpoint with active and total session counts."
  @spec status(CutContract.context()) :: tuple()
  def status(ctx), do: call(ctx, :status)

  defp call(ctx, request) do
    server = Map.get(ctx, :cuts, __MODULE__)
    GenServer.call(server, {ctx, request}, 1000)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :recorder_restarted}
  end

  @doc "Binds the owner to the store epoch and creates its claim table and token secret."
  @impl GenServer
  def init(opts) do
    attachments = Keyword.get(opts, :attachments)
    if attachments, do: Process.flag(:trap_exit, true)
    source = Keyword.fetch!(opts, :store)
    store = callbacks(source, fn -> 1000 end)
    now = store.checkpoint.()
    runtime = Keyword.fetch!(opts, :runtime_id)
    true = Schema.id?(runtime, "ri_") and Schema.id?(now.epoch, "ep_")
    clock = Keyword.get_lazy(opts, :now_us, fn -> clock(store) end)
    named = Keyword.get(opts, :name, __MODULE__) == __MODULE__

    state = %{
      attachments: attachments,
      store: store,
      source: source,
      clock: clock,
      epoch: now.epoch,
      runtime_id: runtime,
      enabled: Keyword.fetch!(opts, :enabled),
      arms: Arms.new(named, now.epoch, clock),
      secret: :crypto.strong_rand_bytes(32),
      sessions: %{},
      work: nil,
      live?: Keyword.get(opts, :live?, fn _ -> true end)
    }

    if named do
      :ets.new(__MODULE__, [:named_table, :protected])

      :ets.insert(
        __MODULE__,
        {:generation, runtime, now.epoch, Keyword.get(opts, :recorder, %{})}
      )
    end

    Process.send_after(self(), :sweep, 1000)
    {:ok, state}
  end

  defp callbacks(store, _) when is_map(store), do: store

  defp callbacks(store, remaining) do
    %{
      checkpoint: fn -> store.checkpoint(remaining.()) end,
      schedule: &store.schedule(&1, &2, &3, remaining.()),
      close: &store.close(&1, remaining.()),
      cancel: &store.cancel(&1, remaining.()),
      scan: &store.scan(&1, remaining.()),
      ingress: &store.ingress/0,
      checkpoint_at: &store.checkpoint_at(&1, remaining.())
    }
  end

  defp clock(store) do
    {:ok, %{origin_native: origin}} = store.ingress.()
    fn -> System.convert_time_unit(System.monotonic_time() - origin, :native, :microsecond) end
  end

  @doc "Serves the claim table or checks the epoch and deadline before handling a request."
  @impl GenServer
  def handle_call(:arms, _, state), do: {:reply, state.arms, state}

  def handle_call({ctx, request}, _, state) do
    clock = state.clock
    remaining = fn -> ceil((ctx.deadline_us - clock.()) / 1000) end
    scoped = %{state | store: callbacks(state.source, remaining)}

    with true <- ctx.epoch == state.epoch and ctx.runtime_id == state.runtime_id,
         %{mono_us: time} = now <- Session.checkpoint(scoped),
         :ok <- deadline(ctx, time),
         {:ok, current} <- sweep(scoped, now) do
      principal = :crypto.hash(:sha256, ctx.principal)
      {result, next} = dispatch(request, principal, current, now)
      {:reply, result, schedule(%{next | store: state.store})}
    else
      false ->
        {:reply, {:error, :recorder_restarted}, state}

      {:error, reason, current} ->
        {:reply, {:error, reason}, schedule(%{current | store: state.store})}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp deadline(ctx, time) when ctx.deadline_us <= time, do: {:error, :timeout}
  defp deadline(_, _), do: :ok

  @doc "Advances session deadlines and reconciles one frozen session in batches."
  @impl GenServer
  def handle_info(:sweep, state) do
    next =
      with %{epoch: _} = now <- Session.checkpoint(state),
           {:ok, current} <- sweep(state, now) do
        current
      else
        {:error, _, current} -> current
        {:error, _} -> state
      end

    Process.send_after(self(), :sweep, 1000)
    {:noreply, schedule(next)}
  end

  def handle_info({:reconcile, id} = request, %{work: %{id: id}} = state) do
    session = Map.fetch!(state.sessions, id)

    with %{epoch: _} = now <- Session.checkpoint(state),
         {:done, gaps} <- Reconcile.step(state.work, session.cut, now, state.store.scan),
         %{epoch: _} = final <- Session.checkpoint(state) do
      gaps = Reconcile.check_retention(session.cut, now, final, gaps)
      sealed = Session.seal(session, gaps, final.evicted_through)
      {:noreply, schedule(put(%{state | work: nil}, sealed))}
    else
      {:more, work} ->
        send(self(), request)
        {:noreply, %{state | work: work}}

      {:error, reason} when reason in [:busy, :timeout] ->
        Process.send_after(self(), request, 10)
        {:noreply, state}

      {:error, _} ->
        {:stop, :normal, state}
    end
  end

  def handle_info({:reconcile, _expired}, state), do: {:noreply, state}

  @doc "Resets any configured attachments for the departing recorder epoch."
  @impl GenServer
  def terminate(_, state) do
    if state.attachments, do: state.attachments.reset(state.epoch)
    :ok
  end

  @doc "Redacts session state and the token secret from GenServer status reports."
  @impl GenServer
  def format_status(status), do: Map.put(status, :state, :redacted)

  defp sweep(state, now) do
    Enum.reduce_while(state.sessions, {:ok, state}, fn {id, s}, {:ok, acc} ->
      sweep_session(acc, id, s, now)
    end)
  end

  defp sweep_session(state, id, s, now) do
    if Session.expired?(s, now.mono_us) do
      unless s.frozen, do: Arms.release(state.arms, s.cut)
      Session.release(s, state)
      work = if state.work && state.work.id != id, do: state.work
      {:cont, {:ok, %{state | sessions: Map.delete(state.sessions, id), work: work}}}
    else
      case Session.advance(s, state, now) do
        {:ok, session} -> {:cont, {:ok, put(state, session)}}
        {:error, reason} -> {:halt, {:error, reason, state}}
      end
    end
  end

  defp schedule(%{work: nil} = state) do
    case Enum.find(state.sessions, fn {_, s} -> s.frozen and s.cut.state == :draining end) do
      nil ->
        state

      {_, s} ->
        send(self(), {:reconcile, s.cut.observation_id})
        %{state | work: Reconcile.start(s.cut)}
    end
  end

  defp schedule(state), do: state

  defp dispatch(:status, _, state, now) do
    active = Enum.count(state.sessions, fn {_, s} -> s.cut.state != :sealed end)
    {{:ok, Map.merge(now, %{active: active, sessions: map_size(state.sessions)})}, state}
  end

  defp dispatch({:recent, since, query}, principal, state, now) do
    {Pages.recent(Map.put(state, :principal, principal), since, query, now), state}
  end

  defp dispatch({:open, opts}, principal, state, now) do
    sessions = Map.values(state.sessions)

    retry = find_retry(sessions, principal, opts.retry_digest)

    cond do
      retry && retry.opts != opts ->
        {{:error, :key_conflict}, state}

      retry ->
        {{:ok, Session.snapshot(retry, state, now)}, state}

      length(sessions) >= 64 or Enum.count(sessions, &(&1.cut.state != :sealed)) >= 16 ->
        {{:error, :capacity}, state}

      true ->
        case Session.open(state, principal, opts) do
          {:ok, session, opening} ->
            {{:ok, Session.snapshot(session, state, opening)}, put(state, session)}

          error ->
            {error, state}
        end
    end
  end

  defp dispatch({op, id}, principal, state, now) do
    with %{principal: ^principal} = s <- Map.get(state.sessions, id),
         {:ok, session, point} <- transition(op, s, state, now) do
      view = Session.snapshot(session, state, point)
      {read(op, view, Map.put(state, :principal, principal), now), put(state, session)}
    else
      {:error, reason, session} -> {{:error, reason}, put(state, session)}
      _ -> {{:error, unknown(id, state.epoch)}, state}
    end
  end

  defp transition(:stop, s, state, now), do: Session.stop(s, state, now)
  defp transition(_, s, _, now), do: {:ok, s, now}

  defp find_retry(_, _, nil), do: nil

  defp find_retry(sessions, principal, digest) do
    Enum.find(sessions, &(&1.principal == principal and &1.opts.retry_digest == digest))
  end

  defp unknown("obs_" <> <<hex::binary-size(32), "_", _::binary-size(32)>>, epoch)
       when "ep_" <> hex != epoch, do: :recorder_restarted

  defp unknown(_, _), do: :observation_expired_or_unknown

  defp put(state, s), do: put_in(state.sessions[s.cut.observation_id], s)

  defp read({:events, query}, session, state, now) do
    with {:ok, page} <- Pages.read(state, session, query, now) do
      {:ok, Map.merge(page, Map.take(session, [:expires_us, :grace_ms]))}
    end
  end

  defp read({:sealed, _}, %{revision: nil}, _, _), do: {:error, :observation_open}

  defp read({:sealed, expected}, s, _, now) when expected == nil or expected == s.revision,
    do: Revision.bind(s.cut, now.evicted_through, s.revision)

  defp read({:sealed, _}, _, _, _), do: {:error, :snapshot_changed}
  defp read(_, s, _, _), do: {:ok, s}
end
