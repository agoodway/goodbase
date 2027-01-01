defmodule GoodBase.Runtime.Production.EventBuffer do
  @moduledoc """
  Passive node writer for a single runtime and policy generation. Start only
  in the production composition, with the node's Access.Lease. An account is
  bound by its first event and forgotten once it has been idle for a history
  window and the life of a page cursor. All bindings die with either process.

  Each account's history has a deadline in an ordered table: when its next row
  expires or its next observation is sealed. A pass looks only at deadlines that
  have come, so accounts without recent events cost it nothing.

  HISTORY supplies trusted account context at the authenticated boundary and
  propagates it alongside the root. Reads take grants from Access.Gate inside
  the audited dispatch. Nothing here authorizes transport or releases bytes.
  """

  use GenServer

  alias GoodBase.Runtime.Observation.Store.Ingress
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.EventBuffer.{Admission, Capture, Draft, Reader, Ring}
  alias GoodBase.Runtime.Production.{Fields, Policy, TenantGrant}

  # A cursor stays valid for this long, and an evicted history would refuse it.
  @cursor_us 60_000_000
  # One pass never keeps staged events waiting for a long run of evictions.
  @evictions 64

  @type binding_handle :: %{
          token: {:ets.tid(), reference()},
          epoch: binary(),
          anchor_us: integer()
        }
  @typedoc "What the node's collector shares with this writer."
  @type source :: %{
          bindings: :ets.tid(),
          slots: :ets.tid(),
          tables: [:ets.tid()],
          node: Admission.node_state(),
          clock: (-> integer()),
          watch: Lease.watch(),
          lease: pid(),
          pin: Policy.pin(),
          runtime_id: binary()
        }
  @type result :: {:ok, map()} | {:error, atom()}

  @doc "Use one writer per node, with its :lease. The optional clock returns elapsed epoch microseconds."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The tables and counters that producers share with this writer."
  @spec source(pid()) :: source()
  def source(server), do: GenServer.call(server, :source)

  @doc "Bind an account from the calling process, exactly as its first event does."
  @spec bind(pid(), binary()) :: {:ok, binding_handle()} | {:error, :unbound}
  def bind(server, account_id) do
    %{bindings: table} = source(server)

    with {:ok, handle} <- Admission.fetch(table, account_id) do
      {:ok, %{token: {table, handle.ref}, epoch: handle.epoch, anchor_us: handle.anchor_us}}
    end
  end

  @doc "Tenant keyset page. Pass :limit, :action and verified :before and :as_of fields."
  @spec list(pid(), TenantGrant.grant(), map()) :: result()
  def list(server, grant, opts \\ %{}), do: read(server, grant, {:list, opts})

  @doc "Fetch one sealed cut, optionally pinned to a previous revision."
  @spec get(pid(), TenantGrant.grant(), binary(), binary() | nil) :: result()
  def get(server, grant, id, revision \\ nil), do: read(server, grant, {:get, id, revision})

  defp read(server, grant, query) do
    GenServer.call(server, {:read, grant, query}, 1000)
  catch
    :exit, {:timeout, _} -> {:error, :deadline}
    :exit, _ -> {:error, :store_unavailable}
  end

  @impl true
  def init(opts) do
    policy = Keyword.fetch!(opts, :policy)
    runtime_id = Keyword.fetch!(opts, :runtime_id)
    lease = Keyword.fetch!(opts, :lease)
    grace = Keyword.get(opts, :grace_ms, 500)

    with true <- Fields.id?(runtime_id, "ri_") and grace in 0..5000,
         {:ok, watch} <- Lease.watch(lease, Policy.pin(policy)) do
      ingress = Ingress.new(Keyword.get(opts, :capacity, 512), nil)
      origin = ingress.origin_native

      clock =
        opts[:clock] ||
          fn ->
            System.convert_time_unit(System.monotonic_time() - origin, :native, :microsecond)
          end

      Process.monitor(lease)
      Process.send_after(self(), :drain, 10)

      state = %{
        ingress: ingress,
        runtime_id: runtime_id,
        policy: policy,
        pin: Policy.pin(policy),
        lease: lease,
        watch: watch,
        clock: clock,
        utc: opts[:utc] || (&DateTime.utc_now/0),
        grace: grace * 1000,
        keep: Policy.limits(policy).history_seconds * 1_000_000 + @cursor_us,
        bindings: :ets.new(__MODULE__, [:public, read_concurrency: true]),
        due: :ets.new(__MODULE__, [:ordered_set]),
        idle: :ets.new(__MODULE__, [:ordered_set]),
        node: Admission.node_state(),
        shared: %{},
        capture: nil,
        rings: %{},
        accounts: %{},
        count: 0,
        bytes: 0,
        roots: 0,
        empty: {true, true}
      }

      shared =
        for {key, settings} <- Policy.settings(policy), into: %{} do
          shared = Admission.shared(state, key, settings)
          Admission.publish(shared, settings)
          {key, shared}
        end

      {:ok, %{state | shared: shared}}
    else
      _ -> {:stop, :invalid_configuration}
    end
  end

  @impl true
  def handle_call(:source, _, state) do
    tables = [state.bindings, state.ingress.slots, state.due, state.idle]

    source =
      state
      |> Map.take([:bindings, :node, :clock, :watch, :lease, :pin, :runtime_id])
      |> Map.merge(%{slots: state.ingress.slots, tables: tables})

    {:reply, source, state}
  end

  def handle_call({:capture, request}, {owner, _}, state) do
    state = if match?({:cut, _, _}, request), do: sweep(state), else: state
    {reply, capture} = Capture.handle(request, owner, state)
    {:reply, reply, %{state | capture: capture}}
  end

  def handle_call({:read, grant, query}, _, state) do
    {state, _} = drain(state)
    {reply, state} = authorized(state, grant, query)
    {:reply, reply, state}
  end

  @impl true
  def handle_info(:drain, state) do
    {state, count} = drain(state)
    state = state |> evict(state.clock.(), @evictions) |> tidy()
    Process.send_after(self(), :drain, if(count == 128, do: 0, else: 10))
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{capture: %{monitor: ref}} = state),
    do: {:noreply, %{state | capture: nil}}

  def handle_info({:DOWN, _, :process, lease, _}, %{lease: lease} = state),
    do: {:noreply, purge(state)}

  def handle_info({:bound, id}, state), do: {:noreply, state |> adopt(id) |> elem(0)}

  @impl true
  def format_status(status), do: Map.new(status, fn {key, _} -> {key, :redacted} end)

  defp authorized(
         %{pin: pin, runtime_id: boot} = state,
         %{policy: pin, binding: %{deployment: deployment, account_id: id, runtime_id: boot}} =
           grant,
         query
       )
       when deployment == pin.deployment do
    with true <- Lease.valid?(state.lease, pin, id),
         {state, %{} = ring} <- adopt(state, id) do
      current = Ring.sweep(ring, state.clock.())
      {Reader.read(current, state, grant, query), replace(state, ring, current)}
    else
      false -> {{:error, :not_found}, state}
      {state, nil} -> {Reader.read(unbound(state, id), state, grant, query), state}
    end
  end

  defp authorized(state, _, _), do: {{:error, :not_found}, state}

  # A recorded account without recent events has an empty history, not an unknown one.
  defp unbound(state, id),
    do: Ring.new(Admission.new(state.shared[:all] || Map.fetch!(state.shared, id), id))

  # Producers publish bindings, so the writer finds one by its account or by a staged row.
  defp adopt(state, key) do
    ref = if is_reference(key), do: key, else: state.accounts[key]

    with nil <- state.rings[ref],
         %{} = handle <- Admission.adopt(state.bindings, state.shared, key) do
      ring = Ring.new(handle)
      :ets.insert(state.idle, {{state.clock.() + state.keep, handle.ref}})

      state = %{
        state
        | rings: Map.put(state.rings, handle.ref, ring),
          accounts: Map.put(state.accounts, handle.account_id, handle.ref)
      }

      {state, ring}
    else
      nil -> {state, nil}
      ring -> {state, ring}
    end
  end

  defp evict(state, _, 0), do: state

  defp evict(state, now, left) do
    case :ets.first(state.idle) do
      {time, ref} = key when time <= now ->
        :ets.delete(state.idle, key)
        state |> retire(state.rings[ref], now) |> evict(now, left - 1)

      _ ->
        state
    end
  end

  defp retire(state, %{count: 0, handle: handle}, now) do
    case Admission.evict(handle, now - state.keep) do
      :evicted ->
        %{
          state
          | rings: Map.delete(state.rings, handle.ref),
            accounts: Map.delete(state.accounts, handle.account_id)
        }

      {:used, at} ->
        :ets.insert(state.idle, {{at + state.keep, handle.ref}})
        state
    end
  end

  defp retire(state, ring, now) do
    :ets.insert(state.idle, {{now + state.keep, ring.handle.ref}})
    state
  end

  # An idle writer allocates too little to collect what it dropped, and the collector
  # would keep paying for that on every check. Collect once when the last event is
  # gone and once when the last binding is. Both need a whole history window first.
  # The minor pass moves the remaining bindings to the old heap, out of later passes.
  defp tidy(state) do
    empty = {state.count == 0, state.rings == %{}}

    if empty > state.empty do
      :erlang.garbage_collect()
      :erlang.garbage_collect(self(), type: :minor)
    end

    %{state | empty: empty}
  end

  # Losing the lease ends this generation for every account at once.
  defp purge(state) do
    for table <- [state.bindings, state.ingress.slots, state.due, state.idle],
        do: :ets.delete_all_objects(table)

    %{
      state
      | capture: Capture.cancel(state.capture),
        rings: %{},
        accounts: %{},
        count: 0,
        bytes: 0,
        roots: 0
    }
  end

  defp replace(state, old, new) do
    ref = new.handle.ref
    {before, next} = {Ring.due(old), Ring.due(new)}

    if before != next do
      if before, do: :ets.delete(state.due, {before, ref})
      if next, do: :ets.insert(state.due, {{next, ref}})
    end

    %{
      state
      | rings: Map.put(state.rings, ref, new),
        count: state.count + new.count - old.count,
        bytes: state.bytes + new.bytes - old.bytes,
        roots: state.roots + map_size(new.roots) - map_size(old.roots)
    }
  end

  defp drain(state) do
    state = sweep(state)
    batch = Ingress.batch(state.ingress)

    # Leave every remaining ticket in order until the renewal resolves.
    Enum.reduce_while(batch, {state, length(batch)}, fn ticket, {state, count} ->
      case write(ticket, state) do
        :pending -> {:halt, {state, 0}}
        state -> {:cont, {state, count}}
      end
    end)
  end

  defp sweep(state), do: sweep(state, state.clock.())

  defp sweep(state, now) do
    case :ets.first(state.due) do
      {time, ref} when time <= now ->
        ring = Map.fetch!(state.rings, ref)
        state |> replace(ring, Ring.sweep(ring, now)) |> sweep(now)

      _ ->
        state
    end
  end

  defp write({ticket, slot}, state) do
    slots = state.ingress.slots
    match = [{{slot, {ticket, :_, :_}}, [], [true]}]

    with [{_, {^ticket, event, {ref, stage, staged}}}] <- :ets.lookup(slots, slot),
         {state, ring} <- adopt(state, ref) do
      claim(state, ring, match, {event, stage, staged})
    else
      _ ->
        :ets.select_delete(slots, match)
        state
    end
  end

  defp claim(state, %{handle: handle} = ring, match, {event, stage, staged}) do
    {before, stamp, detail, terminal} = stage
    slots = state.ingress.slots
    result = Draft.materialize(event, handle)

    with :current <- Lease.status(handle.watch, handle.account_id),
         1 <- :ets.select_delete(slots, match),
         ^stamp <- :atomics.get(handle.node.fence, 1) do
      append(state, ring, result, {before, stamp, detail}, staged)
    else
      :pending ->
        :pending

      :expired ->
        purge(state)

      :inactive ->
        if :ets.select_delete(slots, match) == 1, do: Admission.drop(handle, :context_lost)
        state

      0 ->
        state

      _changed ->
        Admission.shed_row(handle, terminal)
        state
    end
  end

  defp append(state, ring, result, {before, stamp, detail}, staged) do
    case result do
      {:ok, event} when event.bytes <= ring.handle.limits.event_bytes ->
        now = state.clock.()
        current = Ring.sweep(ring, now)
        state = replace(state, ring, current)
        next = commit(state, current, {event, detail}, before, now, staged)
        state = replace(state, current, next)
        %{state | capture: Capture.commit(state.capture, current, next, event.payload, stamp)}

      error ->
        Admission.drop(
          ring.handle,
          if(error == {:error, :projection}, do: :projection, else: :oversize)
        )

        state
    end
  end

  defp commit(state, ring, row, before, now, staged) do
    if now - staged >= ring.handle.limits.history_seconds * 1_000_000 do
      Admission.drop(ring.handle, :expired)
      ring
    else
      Ring.append(ring, row, before, state, now)
    end
  end
end
