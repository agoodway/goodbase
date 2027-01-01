defmodule GoodBase.Runtime.Production.Collector do
  @moduledoc """
  Owns the node's synchronous production telemetry subscription. Start after
  EventBuffer with its :buffer pid. Handlers bind an account at its first event.
  Losing the lease or the writer detaches every handler for good. Operation
  events are attached only when the policy captures a unit.
  """

  use GenServer

  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.Collector.{Breaker, Callback, Memory}
  alias GoodBase.Runtime.Production.{EventBuffer, Policy}
  alias GoodBase.Runtime.Production.EventBuffer.Admission

  @events [
    [:goodbase, :repo, :query]
    | for(
        source <- [:live_view, :live_component],
        phase <- [:start, :stop, :exception],
        do: [:phoenix, source, :handle_event, phase]
      )
  ]
  @operations for phase <- [:start, :stop, :exception], do: [:goodbase, :operation, phase]

  @doc """
  Attaches once for the supplied :runtime_id, :policy and :buffer.
  Optional :on_shed is a nonblocking zero-argument notification to cancel
  pending capture work. Optional :on_window receives one Breaker.window() map
  per finished window, in order. It runs in the collector after the gate is
  published and any trip is shed, so it must not block. Failures are ignored.
  :clock returns monotonic nanoseconds for tests.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @typedoc """
  Breaker.status() plus this collector's rejections. :mode is :detached once
  the subscription is gone.
  """
  @type status :: %{
          required(:mode) => Breaker.mode() | :detached,
          required(:rejected_roots) => %{atom() => integer()},
          required(:staged_rows_shed) => integer(),
          optional(atom()) => term()
        }

  @doc """
  Local operator counters only. Never include this in tenant responses.
  :last_window gives the most recent window's roots, roots over Breaker.limit_ns(),
  their summed Runtime handler time and verdict.
  """
  @spec status() :: status()
  def status, do: GenServer.call(__MODULE__, :status)

  @doc "Returns a bounded snapshot without live subscription data."
  @impl true
  @spec handle_call(:status, GenServer.from(), map()) :: {:reply, status(), map()}
  def handle_call(:status, _, state) do
    status = Map.merge(Breaker.status(state.breaker), rejections(state))
    {:reply, if(state.subscription, do: status, else: %{status | mode: :detached}), state}
  end

  # The writer can outlive a collector, so report only what this one rejected.
  defp rejections(%{source: source, baseline: before}) do
    now = Admission.rejections(source.node)

    %{
      rejected_roots:
        Map.merge(now.rejected_roots, before.rejected_roots, fn _, count, base -> count - base end),
      staged_rows_shed: now.staged_rows_shed - before.staged_rows_shed
    }
  end

  @doc "Checks the live lease before making the subscription visible."
  @impl true
  @spec init(keyword()) :: {:ok, map()} | {:stop, :unbound}
  def init(opts) do
    Process.flag(:trap_exit, true)
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    table = :ets.whereis(__MODULE__)
    runtime = Keyword.fetch!(opts, :runtime_id)
    policy = Keyword.fetch!(opts, :policy)
    buffer = Keyword.fetch!(opts, :buffer)
    pin = Policy.pin(policy)

    with %{runtime_id: ^runtime, pin: ^pin} = source <- EventBuffer.source(buffer),
         true <- Lease.valid?(source.lease, pin) do
      clock = Keyword.get(opts, :clock, fn -> System.monotonic_time(:nanosecond) end)
      :ets.insert(table, {:bindings, source.bindings})

      state = %{
        table: table,
        source: source,
        events: events(policy),
        owners: [Process.monitor(buffer), Process.monitor(source.lease)],
        writer: buffer,
        breaker: Breaker.new(clock.()),
        baseline: Admission.rejections(source.node),
        clock: clock,
        on_shed: Keyword.get(opts, :on_shed, fn -> :ok end),
        on_window: Keyword.get(opts, :on_window, fn _ -> :ok end),
        subscription: nil
      }

      state = check_breaker(state)
      schedule(state)
      {:ok, %{state | subscription: attach(state)}}
    else
      _ -> {:stop, :unbound}
    end
  catch
    _, _ -> {:stop, :unbound}
  end

  defp events(policy) do
    captures? =
      Enum.any?(Policy.settings(policy), fn {_, settings} ->
        Policy.captures(settings) != %{}
      end)

    if captures?, do: @events ++ @operations, else: @events
  end

  defp attach(%{table: table, source: source, clock: clock, events: events}) do
    subscription = {{table, source.bindings}, make_ref(), clock}
    unsubscribe()
    :ok = :telemetry.attach_many(__MODULE__, @events, &Callback.handle/4, subscription)

    if events != @events do
      :ok =
        :telemetry.attach_many(
          {__MODULE__, :operation},
          @operations,
          &Callback.handle/4,
          subscription
        )
    end

    subscription
  end

  defp unsubscribe do
    :telemetry.detach({__MODULE__, :operation})
    :telemetry.detach(__MODULE__)
  end

  defp schedule(state) do
    remaining = state.breaker.deadline - state.clock.()
    delay = div(max(remaining, 1) + 999_999, 1_000_000)
    Process.send_after(self(), :tick, min(delay, 1_000))
  end

  @doc "Detaches with the lease or the writer, and repairs detached telemetry handlers."
  @impl true
  @spec handle_info(term(), map()) :: {:noreply, map()}
  def handle_info({:DOWN, ref, :process, _, _}, state) do
    if ref in state.owners do
      :ets.delete_all_objects(state.table)
      unsubscribe()
      {:noreply, %{state | subscription: nil}}
    else
      {:noreply, state}
    end
  end

  def handle_info(_, %{subscription: nil} = state), do: {:noreply, state}

  def handle_info(:tick, state) do
    {:noreply, state} = handle_info(:check, state)
    schedule(state)
    {:noreply, state}
  end

  def handle_info(:check, state) do
    state = check_breaker(state)

    if Enum.all?(state.events, &attached?(&1, state.subscription)) do
      {:noreply, state}
    else
      %{bindings: table, node: node, clock: clock} = state.source
      Admission.outage(table, node, clock.())
      {:noreply, %{state | subscription: attach(state)}}
    end
  end

  defp check_breaker(state) do
    bytes = Memory.bytes(state.writer, [state.table | state.source.tables])
    breaker = Breaker.check(state.breaker, state.clock.(), bytes)
    Breaker.publish(breaker, state.table)

    if breaker.trips > state.breaker.trips do
      Admission.shed(state.source.bindings, state.source.slots, state.source.node)
      notify(state.on_shed)
    end

    for window <- breaker.windows, do: notify(fn -> state.on_window.(window) end)

    %{state | breaker: breaker}
  end

  defp notify(fun) do
    fun.()
  catch
    _, _ -> :ok
  end

  defp attached?(event, subscription) do
    id = if event in @operations, do: {__MODULE__, :operation}, else: __MODULE__

    Enum.any?(
      :telemetry.list_handlers(event),
      &(&1.id == id and &1.config == subscription)
    )
  end

  @doc "Invalidates callback lookups before removing the subscription."
  @impl true
  @spec terminate(term(), map()) :: :ok
  def terminate(_, state) do
    :ets.delete(state.table)
    unsubscribe()
    :ok
  end

  @doc "Suppresses collector state in diagnostic reports."
  @impl true
  @spec format_status(map()) :: map()
  def format_status(status), do: Map.new(status, fn {key, _} -> {key, :redacted} end)
end
