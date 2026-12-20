defmodule GoodBase.Runtime.Production.Links do
  @moduledoc """
  Node-local attachment coordinator. Start before IncidentService with the
  validated :policy, account :leases and trusted local :sink module. Work
  lives in the database. Notifications only accelerate the next bounded scan.
  """
  use GenServer
  @behaviour GoodBase.Runtime.Production.IncidentService.Links

  alias GoodBase.Runtime.IncidentSink
  alias GoodBase.Runtime.Production.Links.{Binding, Delivery}
  alias GoodBase.Runtime.Production.Policy

  @doc "Start one coordinator for this node's production profile."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  @doc "Resolve only currently enabled modes for this exact tenant."
  @spec capabilities(IncidentSink.tenant()) :: [:existing | :local_performance] | :unavailable
  def capabilities(tenant), do: lookup(tenant, :unavailable, &Binding.capabilities(&1, tenant))

  @impl true
  @doc "Check the durable association and revalidate its exact target."
  @spec status(IncidentSink.tenant(), binary()) :: IncidentSink.link()
  def status(tenant, id), do: lookup(tenant, :unavailable, &Binding.status(&1, tenant, id))

  @impl true
  @doc "Verify one bounded page of incident links in a single worker."
  @spec statuses(IncidentSink.tenant(), [binary()]) :: {list(), map()} | :unavailable
  def statuses(tenant, ids), do: lookup(tenant, :unavailable, &Binding.statuses(&1, tenant, ids))

  @impl true
  @doc "Confirm a live scoped association for the authorized incident reader."
  @spec reverse_lookup(IncidentSink.tenant(), binary()) :: :ok | :not_found | :unsupported
  def reverse_lookup(tenant, id),
    do: lookup(tenant, :unsupported, &Binding.reverse(&1, tenant, id))

  defp lookup(tenant, fallback, fun) do
    with %{timeout: timeout} = binding <- GenServer.call(__MODULE__, {:binding, tenant}, 100),
         task <- Task.async(fn -> safe_lookup(fun, binding, fallback) end),
         {:ok, result} <- Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      result
    else
      _ -> fallback
    end
  catch
    _, _ -> fallback
  end

  defp safe_lookup(fun, binding, fallback) do
    fun.(binding)
  catch
    _, _ -> fallback
  end

  @impl true
  @doc "Signal work without waiting for the adapter or the database."
  @spec wake(binary()) :: :ok
  def wake(deployment), do: GenServer.cast(__MODULE__, {:wake, deployment})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    policy = Keyword.fetch!(opts, :policy)
    leases = Keyword.fetch!(opts, :leases)
    sink = Keyword.get(opts, :sink)
    if is_atom(sink), do: Code.ensure_loaded(sink)

    ctx = %{
      policy: policy,
      pin: Policy.pin(policy),
      leases: leases,
      sink: sink,
      limits: Policy.limits(policy)
    }

    state = %{ctx: ctx, task: nil, timer: nil, again: false}
    if IncidentSink.available?(sink), do: {:ok, state, {:continue, :scan}}, else: {:ok, state}
  end

  @impl true
  def format_status(status), do: Map.new(status, fn {k, _} -> {k, :redacted} end)

  @impl true
  def handle_continue(:scan, state), do: scan(state)

  @impl true
  def handle_call({:binding, tenant}, _, state),
    do: {:reply, Binding.new(state.ctx, tenant), state}

  @impl true
  def handle_cast({:wake, dep}, %{ctx: %{pin: %{deployment: dep}}} = state), do: scan(state)
  def handle_cast(_, state), do: {:noreply, state}

  @impl true
  def handle_info({:timeout, timer, :scan}, %{timer: timer} = state), do: scan(state)

  def handle_info({ref, _}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    schedule(state)
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: %{ref: ref}} = state),
    do: schedule(state)

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, %{task: task, ctx: ctx}) do
    if task, do: Task.yield(task, ctx.limits.attachment_ms) || Task.shutdown(task, :brutal_kill)
    :ok
  end

  defp schedule(state) do
    timer = :erlang.start_timer(if(state.again, do: 0, else: 500), self(), :scan)
    {:noreply, %{state | timer: timer, task: nil, again: false}}
  end

  defp scan(%{task: nil} = state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    ctx = state.ctx
    task = Task.async(fn -> Delivery.scan(ctx) end)
    {:noreply, %{state | task: task, timer: nil}}
  end

  defp scan(state), do: {:noreply, %{state | again: true}}
end
