defmodule GoodBase.Runtime.Production.EventBuffer do
  @moduledoc """
  Passive node writer for a single runtime and policy generation. Start only
  in the production composition. Bind each authorized account's Access.Lease
  once. A binding is private to the emitter and dies with either process.

  HISTORY supplies trusted account context at the authenticated boundary and
  propagates it alongside the root. Reads take grants from Access.Gate inside
  the audited dispatch. Nothing here authorizes transport or releases bytes.
  """

  use GenServer

  alias GoodBase.Runtime.Observation.Store.Ingress
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Fields, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.EventBuffer.{Admission, Capture, Projection, Reader, Ring}

  @type context :: %{
          deployment: binary(),
          account_id: binary(),
          runtime_id: binary(),
          epoch: binary(),
          root_id: binary()
        }
  @type binding_handle :: %{
          token: {:ets.tid(), reference()},
          epoch: binary(),
          origin_native: integer(),
          anchor_utc: DateTime.t()
        }
  @type result :: {:ok, map()} | {:error, atom()}

  @doc "Use one writer per node. The optional clock returns elapsed epoch microseconds."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Registers one live lease. Supply trusted {module, event} to action mappings."
  @spec bind(pid(), binary(), pid(), map()) :: {:ok, binding_handle()} | {:error, atom()}
  def bind(server, account_id, lease, aliases \\ %{}),
    do: GenServer.call(server, {:bind, account_id, lease, aliases})

  @doc "Projects only after matching the trusted context against the live partition."
  @spec stage(binding_handle(), context(), (-> map())) :: :ok | {:error, atom()}
  def stage(%{token: token}, context, producer), do: Admission.stage(token, context, producer)
  def stage(_, _, _), do: {:error, :unbound}

  @doc "Record an attributable upstream gap without manufacturing an event."
  @spec record_loss(
          binding_handle(),
          context(),
          :projection | :context_lost | :handler_down | :overload | :sampling
        ) ::
          :ok | {:error, atom()}
  def record_loss(%{token: token}, context, reason),
    do: Admission.record_loss(token, context, reason)

  def record_loss(_, _, _), do: {:error, :unbound}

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
    grace = Keyword.get(opts, :grace_ms, 500)

    if Fields.id?(runtime_id, "ri_") and grace in 0..5000 do
      ingress = Ingress.new(Keyword.get(opts, :capacity, 512), nil)
      origin = ingress.origin_native

      clock =
        opts[:clock] ||
          fn ->
            System.convert_time_unit(System.monotonic_time() - origin, :native, :microsecond)
          end

      Process.send_after(self(), :drain, 10)

      {:ok,
       %{
         ingress: ingress,
         runtime_id: runtime_id,
         policy: policy,
         pin: Policy.pin(policy),
         clock: clock,
         utc: opts[:utc] || (&DateTime.utc_now/0),
         grace: grace * 1000,
         bindings: :ets.new(__MODULE__, [:protected, read_concurrency: true]),
         rate: :atomics.new(1, []),
         capture: nil,
         rings: %{},
         accounts: %{},
         count: 0,
         bytes: 0,
         roots: 0
       }}
    else
      {:stop, :invalid_configuration}
    end
  end

  @impl true
  def handle_call({:bind, id, lease, aliases}, _, state) do
    with {:ok, _} <- Policy.account(state.policy, state.pin, id),
         false <- Map.has_key?(state.accounts, id),
         true <- Projection.aliases?(aliases),
         true <- Lease.valid?(lease, state.pin, id) do
      handle = Admission.new(state, id, lease, aliases)
      :ets.insert(state.bindings, {handle.ref, handle})

      binding =
        state.ingress
        |> Map.take([:epoch, :origin_native, :anchor_utc])
        |> Map.put(:token, {state.bindings, handle.ref})

      {:reply, {:ok, binding},
       %{
         state
         | rings: Map.put(state.rings, handle.ref, Ring.new(handle)),
           accounts: Map.put(state.accounts, id, handle.ref)
       }}
    else
      _ -> {:reply, {:error, :unbound}, state}
    end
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
    Process.send_after(self(), :drain, if(count == 128, do: 0, else: 10))
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{capture: %{monitor: ref}} = state),
    do: {:noreply, %{state | capture: nil}}

  def handle_info({:DOWN, ref, :process, _, _}, state), do: {:noreply, revoke(state, ref)}

  @impl true
  def format_status(status), do: Map.new(status, fn {key, _} -> {key, :redacted} end)

  defp authorized(
         %{pin: pin, runtime_id: boot} = state,
         %{policy: pin, binding: %{deployment: deployment, account_id: id, runtime_id: boot}} =
           grant,
         query
       )
       when deployment == pin.deployment do
    ref = state.accounts[id]

    case state.rings[ref] do
      nil ->
        {{:error, :not_found}, state}

      ring ->
        if valid?(ring, state) do
          current = Ring.sweep(ring, state.clock.())
          {Reader.read(current, state, grant, query), replace(state, ring, current)}
        else
          {{:error, :not_found}, revoke(state, ref)}
        end
    end
  end

  defp authorized(state, _, _), do: {{:error, :not_found}, state}

  defp valid?(ring, state), do: Lease.valid?(ring.handle.lease, state.pin, ring.handle.account_id)

  defp revoke(state, ref) do
    case state.rings[ref] do
      nil ->
        state

      ring ->
        :ets.delete(state.bindings, ref)
        :ets.match_delete(state.ingress.slots, {:_, {:_, :_, {ref, :_, :_}}})
        Process.demonitor(ref, [:flush])
        state = replace(state, ring, Ring.new(ring.handle))

        %{
          state
          | capture: Capture.cancel(state.capture, ring.handle.account_id),
            accounts: Map.delete(state.accounts, ring.handle.account_id),
            rings: Map.delete(state.rings, ref)
        }
    end
  end

  defp replace(state, old, new) do
    %{
      state
      | rings: Map.put(state.rings, new.handle.ref, new),
        count: state.count + new.count - old.count,
        bytes: state.bytes + new.bytes - old.bytes,
        roots: state.roots + map_size(new.roots) - map_size(old.roots)
    }
  end

  defp drain(state) do
    state = sweep(state)
    batch = Ingress.batch(state.ingress)
    {Enum.reduce(batch, state, &write/2), length(batch)}
  end

  defp sweep(state) do
    now = state.clock.()

    Enum.reduce(state.rings, state, fn {_, ring}, acc ->
      replace(acc, ring, Ring.sweep(ring, now))
    end)
  end

  defp write({ticket, slot}, state) do
    slots = state.ingress.slots
    match = [{{slot, {ticket, :_, :_}}, [], [true]}]

    with [{_, {^ticket, event, {ref, {before, stamp}, staged}}}] <- :ets.lookup(slots, slot),
         {:ok, ring} <- Map.fetch(state.rings, ref) do
      cond do
        not valid?(ring, state) ->
          revoke(state, ref)

        :ets.select_delete(slots, match) == 0 ->
          state

        :atomics.get(ring.handle.fence, 1) != stamp ->
          Admission.drop(ring.handle, :overload)
          state

        true ->
          now = state.clock.()
          current = Ring.sweep(ring, now)
          state = replace(state, ring, current)
          next = commit(state, current, event, before, now, staged)
          state = replace(state, current, next)
          %{state | capture: Capture.commit(state.capture, current, next, event.payload, stamp)}
      end
    else
      _ ->
        :ets.select_delete(slots, match)
        state
    end
  end

  defp commit(state, ring, event, before, now, staged) do
    if now - staged >= ring.handle.limits.history_seconds * 1_000_000 do
      Admission.drop(ring.handle, :expired)
      ring
    else
      Ring.append(ring, event, before, state, now)
    end
  end
end
