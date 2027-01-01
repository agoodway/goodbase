defmodule GoodBase.Runtime.Production.Collector do
  @moduledoc """
  Owns the node's synchronous production telemetry subscription. Start after
  EventBuffer.bind/4 with one writer generation and a map of account IDs to
  {lease, binding}. Losing a lease removes only that tenant. Rebinding
  requires a new collector generation.
  """

  use GenServer

  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.Collector.{Breaker, Callback, Memory}
  alias GoodBase.Runtime.Production.{EventBuffer, Fields, Policy}
  alias GoodBase.Runtime.Production.EventBuffer.Admission

  @events [
    [:goodbase, :repo, :query]
    | for(
        source <- [:live_view, :live_component],
        phase <- [:start, :stop, :exception],
        do: [:phoenix, source, :handle_event, phase]
      )
  ]

  @doc """
  Attaches once for the supplied :runtime_id, :policy and :bindings.
  Optional :on_shed is a nonblocking zero-argument notification to cancel
  pending capture work. :clock returns monotonic nanoseconds for tests.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Local operator counters only. Never include this in tenant responses."
  @spec status() :: map()
  def status, do: GenServer.call(__MODULE__, :status)

  @doc "Returns a bounded snapshot without live subscription data."
  @impl true
  @spec handle_call(:status, GenServer.from(), map()) :: {:reply, map(), map()}
  def handle_call(:status, _, state) do
    status = Breaker.status(state.breaker)
    {:reply, if(state.subscription, do: status, else: %{status | mode: :detached}), state}
  end

  @doc "Checks live leases before making the subscription visible."
  @impl true
  @spec init(keyword()) :: {:ok, map()} | {:stop, :unbound}
  def init(opts) do
    Process.flag(:trap_exit, true)
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    table = :ets.whereis(__MODULE__)
    runtime = Keyword.fetch!(opts, :runtime_id)
    policy = Keyword.fetch!(opts, :policy)
    bindings = Keyword.fetch!(opts, :bindings)

    with true <- Fields.id?(runtime, "ri_") and map_size(bindings) > 0,
         [{writer, _epoch}] <- bindings |> Map.values() |> Enum.map(&generation/1) |> Enum.uniq(),
         owner when is_pid(owner) <- :ets.info(writer, :owner),
         true <- Enum.all?(bindings, &register(table, &1, policy, runtime)) do
      {_, %{token: {_, ref}}} = bindings |> Map.values() |> hd()
      [{_, %{ingress: %{slots: slots}}}] = :ets.lookup(writer, ref)
      clock = Keyword.get(opts, :clock, fn -> System.monotonic_time(:nanosecond) end)
      breaker = Breaker.new(clock.())

      state = %{
        table: table,
        writer: Process.monitor(owner),
        owner: owner,
        tables: [table, writer, slots],
        breaker: breaker,
        clock: clock,
        on_shed: Keyword.get(opts, :on_shed, fn -> :ok end),
        subscription: nil
      }

      state = check_breaker(state)
      schedule(state)
      {:ok, %{state | subscription: attach(table, clock)}}
    else
      _ -> {:stop, :unbound}
    end
  catch
    _, _ -> {:stop, :unbound}
  end

  defp generation({_, %{token: {writer, _}, epoch: epoch}}), do: {writer, epoch}

  defp register(table, {account, {lease, binding}}, policy, runtime) do
    pin = Policy.pin(policy)

    if Lease.valid?(lease, pin, account) do
      ref = Process.monitor(lease)
      {:ok, config} = Policy.account(policy, pin, account)
      failure_lease = if Enum.any?(config.rules, &(&1.link == :existing)), do: lease
      binding = Map.put(binding, :failure_lease, failure_lease)

      context = %{
        account_id: account,
        deployment: pin.deployment,
        runtime_id: runtime,
        epoch: binding.epoch
      }

      :ets.insert(table, [{account, ref, :atomics.new(1, [])}, {ref, binding, context}])
    else
      false
    end
  end

  defp attach(table, clock) do
    subscription = {table, make_ref(), clock}
    :telemetry.detach(__MODULE__)
    :ok = :telemetry.attach_many(__MODULE__, @events, &Callback.handle/4, subscription)
    subscription
  end

  defp schedule(state) do
    remaining = state.breaker.deadline - state.clock.()
    delay = div(max(remaining, 1) + 999_999, 1_000_000)
    Process.send_after(self(), :tick, min(delay, 1_000))
  end

  @doc "Revokes lost bindings and repairs detached telemetry handlers."
  @impl true
  @spec handle_info(term(), map()) :: {:noreply, map()}
  def handle_info({:DOWN, ref, :process, _, _}, %{writer: ref} = state) do
    detach(state)
  end

  def handle_info({:DOWN, ref, :process, _, _}, state) do
    case :ets.take(state.table, ref) do
      [{_, _, context}] -> :ets.delete(state.table, context.account_id)
      [] -> :ok
    end

    if :ets.info(state.table, :size) == 1, do: detach(state), else: {:noreply, state}
  end

  def handle_info(_, %{subscription: nil} = state), do: {:noreply, state}

  def handle_info(:tick, state) do
    {:noreply, state} = handle_info(:check, state)
    schedule(state)
    {:noreply, state}
  end

  def handle_info(:check, state) do
    state = check_breaker(state)

    if Enum.all?(@events, &attached?(&1, state.subscription)) do
      {:noreply, state}
    else
      for_each_binding(state, &EventBuffer.record_loss(&1, &2, :handler_down))
      {:noreply, %{state | subscription: attach(state.table, state.clock)}}
    end
  end

  defp check_breaker(state) do
    bytes = Memory.bytes(state.owner, state.tables)
    breaker = Breaker.check(state.breaker, state.clock.(), bytes)
    Breaker.publish(breaker, state.table)

    if breaker.trips > state.breaker.trips do
      for_each_binding(state, &Admission.shed(&1.token, &2))
      notify(state.on_shed)
    end

    %{state | breaker: breaker}
  end

  defp for_each_binding(state, fun) do
    :ets.foldl(
      fn
        {ref, binding, context}, _ when is_reference(ref) ->
          fun.(binding, Map.put(context, :root_id, Context.id("root_")))

        _, acc ->
          acc
      end,
      :ok,
      state.table
    )
  end

  defp notify(fun) do
    fun.()
  catch
    _, _ -> :ok
  end

  defp attached?(event, subscription) do
    Enum.any?(
      :telemetry.list_handlers(event),
      &(&1.id == __MODULE__ and &1.config == subscription)
    )
  end

  defp detach(state) do
    :ets.delete_all_objects(state.table)
    :telemetry.detach(__MODULE__)
    {:noreply, %{state | subscription: nil}}
  end

  @doc "Invalidates callback lookups before removing the subscription."
  @impl true
  @spec terminate(term(), map()) :: :ok
  def terminate(_, state) do
    :ets.delete(state.table)
    :telemetry.detach(__MODULE__)
    :ok
  end

  @doc "Suppresses collector state in diagnostic reports."
  @impl true
  @spec format_status(map()) :: map()
  def format_status(status), do: Map.new(status, fn {key, _} -> {key, :redacted} end)
end
