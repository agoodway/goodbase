defmodule GoodBase.Plugins.Reconciler do
  @moduledoc "Repairs node-local workers from primary reads. Notifications only accelerate repair."
  use GenServer
  import Ecto.Query
  alias GoodBase.Accounts.Account

  alias GoodBase.Plugins.{
    Activation,
    ActivationCatalog,
    Binding,
    Cache,
    Children,
    Lease,
    Projections,
    Registration,
    Runtime,
    Worker
  }

  alias GoodBase.Repo
  @topic "goodbase:plugins"
  @registry GoodBase.Plugins.Registry

  @doc "Starts the local reconciler under the plugin supervisor."
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  @doc "Requests immediate host repair."
  def repair, do: GenServer.call(__MODULE__, :repair, :infinity)
  @doc "Returns sanitized local health."
  def status, do: GenServer.call(__MODULE__, :status)

  @doc "Samples local child and retry state for an authorized projection without requesting repair."
  def observe(ids), do: GenServer.call(__MODULE__, {:observe, ids}, 300)

  @doc "Evicts derived data and sends a best-effort post-commit hint."
  def notify(a, p, r) do
    Cache.evict(a)
    :ok = Phoenix.PubSub.broadcast(GoodBase.PubSub, @topic, {:binding_changed, a, p, r})
  catch
    _, _ -> count(:notification_failure)
  end

  @doc "Counts execution and notification failures without recording invocation data."
  def count(event) when event in [:stale, :notification_failure] do
    GenServer.cast(__MODULE__, {:count, event})
    metric(event, %{count: 1})
  end

  @impl true
  def handle_cast({:count, event}, state), do: {:noreply, Map.update!(state, event, &(&1 + 1))}

  defp metric(event, values), do: :telemetry.execute([:goodbase, :plugins, event], values, %{})

  @impl true
  def init(_) do
    send(self(), :sweep)

    {:ok,
     %{
       subscription: nil,
       timer: nil,
       registry: nil,
       children: %{},
       retry: %{},
       pending: MapSet.new(),
       last_success: nil,
       blocked: 0,
       failures: 0,
       stale: 0,
       notification_failure: 0,
       degraded: true
     }}
  end

  @impl true
  def handle_call(:repair, _, state) do
    next = sweep(state)
    {:reply, health(next), next}
  end

  def handle_call(:status, _, state), do: {:reply, health(state), state}

  def handle_call({:observe, ids}, _, state) do
    observations = Map.new(ids, &{&1, observation(state, &1)})
    {:reply, {state.degraded, observations}, state}
  end

  defp observation(state, id) do
    cond do
      Map.has_key?(state.children, id) -> :started
      match?({_, :failure}, state.retry[id]) -> :retrying
      true -> :pending
    end
  end

  defp health(state) do
    lag = if state.last_success, do: DateTime.diff(DateTime.utc_now(), state.last_success)

    state
    |> Map.take([:last_success, :blocked, :failures, :degraded, :stale, :notification_failure])
    |> Map.put(:lag, lag)
    |> Map.put(:children, map_size(state.children))
  end

  @impl true
  def handle_info(:sweep, state), do: {:noreply, sweep(state)}

  def handle_info({:binding_changed, a, _, _}, state) do
    Cache.evict(a)
    if MapSet.size(state.pending) == 0, do: Process.send_after(self(), :refresh, 25)
    {:noreply, %{state | pending: MapSet.put(state.pending, a)}}
  end

  def handle_info(:refresh, state) do
    accounts = state.pending
    state = %{state | pending: MapSet.new()}
    {:noreply, refresh(state, accounts)}
  end

  def handle_info({:DOWN, r, _, _, _}, %{registry: r} = state) do
    # A registry restart invalidates every local name. The account tree restarts
    # Children and then this reconciler, after all old owners have drained.
    Supervisor.stop(Children, :shutdown)
    {:stop, {:shutdown, :registry_down}, state}
  end

  def handle_info({:DOWN, r, _, _, _}, %{subscription: r} = state),
    do: {:noreply, sweep(%{state | subscription: nil})}

  def handle_info({:DOWN, _, _, pid, _}, state) do
    case Enum.find(state.children, fn {_, {child, _}} -> child == pid end) do
      nil ->
        {:noreply, state}

      {id, _} ->
        {:noreply, backoff(%{state | children: Map.delete(state.children, id)}, id, :failure)}
    end
  end

  def handle_info({:retry, {ref, _, _} = id}, state) do
    case state.retry[id] do
      {n, reason} when reason in [:busy, :failure] ->
        next = put_in(state.retry[id], {n, false})
        {:noreply, refresh(next, MapSet.new([ref.account_id]))}

      _ ->
        {:noreply, state}
    end
  end

  defp refresh(state, accounts) do
    if MapSet.size(accounts) == 0 do
      state
    else
      rows = page(nil, [], MapSet.to_list(accounts))
      {wanted, _} = desired(rows)
      reconcile(state, wanted, accounts)
    end
  catch
    _, _ -> schedule(%{state | degraded: true})
  end

  defp sweep(%{registry: nil} = state) do
    case Process.whereis(@registry) do
      nil ->
        Process.send_after(self(), :sweep, 25)
        state

      pid ->
        sweep(%{state | registry: Process.monitor(pid), children: local_children()})
    end
  end

  defp sweep(state) do
    state = %{state | pending: MapSet.new()}
    state = subscribe(state)

    runtime =
      Runtime.repair(GoodBase.Plugins.catalog())

    case scan() do
      {:ok, rows} ->
        Cache.prune(MapSet.new(rows, &Cache.key/1))
        {wanted, blocked} = desired(rows)
        next = reconcile(state, wanted, nil)

        metric(:sweep, %{
          blocked: blocked,
          children: map_size(next.children),
          lag: health(state).lag || 0
        })

        schedule(%{
          next
          | last_success: DateTime.utc_now(),
            blocked: blocked,
            degraded: runtime == :error or is_nil(next.subscription)
        })

      :error ->
        schedule(%{state | degraded: true})
    end
  end

  defp schedule(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    delay = if state.degraded, do: 5000, else: 60_000
    %{state | timer: Process.send_after(self(), :sweep, delay + :rand.uniform(500))}
  end

  defp subscribe(%{subscription: nil} = state) do
    pid = Process.whereis(GoodBase.PubSub)
    :ok = Phoenix.PubSub.subscribe(GoodBase.PubSub, @topic)
    %{state | subscription: Process.monitor(pid)}
  catch
    _, _ -> state
  end

  defp subscribe(state), do: state

  defp scan do
    :ok = Projections.repair()
    {:ok, page(nil, [], nil)}
  catch
    _, _ -> :error
  end

  defp page(cursor, acc, accounts) do
    q =
      from b in Binding,
        join: a in Account,
        on: a.id == b.account_id,
        where: b.enabled and a.status == :active,
        order_by: [b.account_id, b.plugin_id],
        limit: 200,
        select:
          struct(b, [
            :account_id,
            :mode,
            :source_generation,
            :enabled,
            :plugin_id,
            :revision,
            :generation,
            :contract_id,
            :settings_version,
            :capabilities
          ])

    q =
      if cursor,
        do:
          from(b in q,
            where:
              fragment(
                "(?, ?) > (?, ?)",
                b.account_id,
                b.plugin_id,
                type(^cursor.account_id, b.account_id),
                type(^cursor.plugin_id, b.plugin_id)
              )
          ),
        else: q

    q = if accounts, do: from(b in q, where: b.account_id in ^accounts), else: q
    rows = Repo.all(q, log: false)
    if length(rows) == 200, do: page(List.last(rows), rows ++ acc, accounts), else: rows ++ acc
  end

  defp desired(rows) do
    Enum.reduce(rows, {%{}, 0}, fn row, {acc, n} ->
      case ActivationCatalog.lookup(row) do
        {:ok, entry} -> {Map.merge(acc, specs(row, entry)), n}
        _ -> {acc, n + 1}
      end
    end)
  end

  defp specs(row, entry) do
    ref = Activation.reference(row)

    workers =
      for {key, spec} <- entry.workers, key in row.capabilities, into: %{} do
        id = {ref, :worker, key}
        {id, {Worker, {id, ref, key, spec}}}
      end

    catalog = GoodBase.Plugins.catalog()

    workers =
      for runtime <- Registration.list(catalog, :runtime),
          runtime.plugin_id == row.plugin_id,
          runtime.options.scope == :account,
          policy = Map.fetch!(catalog.lifecycle, {runtime.plugin_id, runtime.key}),
          Runtime.selected?(catalog, policy),
          runtime.capability in row.capabilities,
          into: workers do
        id = {ref, :runtime, runtime.key}

        {id,
         Supervisor.child_spec({Runtime.Owner, {id, runtime, ref, policy, nil}},
           shutdown: policy.owner_shutdown_ms
         )}
      end

    live = ActivationCatalog.adapter(:live)

    for key <- entry.live, live != nil, key in row.capabilities, into: workers do
      id = {ref, :live, key}
      {id, {live, {ref, key, {:via, Registry, {@registry, id}}}}}
    end
  end

  defp local_children do
    local = Registry.select(@registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    Map.new(local, fn {id, pid} -> {id, {pid, Process.monitor(pid)}} end)
  end

  defp outside?(_, nil), do: false
  defp outside?({ref, _, _}, accounts), do: not MapSet.member?(accounts, ref.account_id)

  defp lifecycle_order(children, ranks, direction) do
    Enum.sort_by(
      children,
      fn {{ref, _, _}, _} -> Map.get(ranks, ref.plugin_id, -1) end,
      direction
    )
  end

  defp reconcile(state, wanted, accounts) do
    ranks = GoodBase.Plugins.catalog().order |> Enum.with_index() |> Map.new()
    retiring = lifecycle_order(state.children, ranks, :desc)
    starting = lifecycle_order(wanted, ranks, :asc)

    state =
      Enum.reduce(retiring, state, fn {id, {pid, r}}, acc ->
        if outside?(id, accounts) or Map.has_key?(wanted, id) or still_wanted?(id) do
          acc
        else
          Process.demonitor(r, [:flush])
          DynamicSupervisor.terminate_child(Children, pid)
          %{acc | children: Map.delete(acc.children, id)}
        end
      end)

    retry =
      Map.filter(state.retry, fn {id, _} -> outside?(id, accounts) or Map.has_key?(wanted, id) end)

    Enum.reduce(starting, %{state | retry: retry}, &start/2)
  end

  defp still_wanted?({_, :runtime, _}), do: false

  defp still_wanted?({ref, kind, key}) do
    case Activation.check(ref, key) do
      {:ok, {row, entry}} -> Map.has_key?(specs(row, entry), {ref, kind, key})
      {:error, {:unavailable, :database}} -> true
      _ -> false
    end
  end

  defp track(state, id, pid), do: put_in(state.children[id], {pid, Process.monitor(pid)})

  defp start({id, spec}, state) do
    if state.children[id] || match?({_, reason} when reason in [:busy, :failure], state.retry[id]) do
      state
    else
      case DynamicSupervisor.start_child(Children, spec) do
        {:ok, pid} -> track(state, id, pid)
        {:error, {:already_started, pid}} -> track(state, id, pid)
        {:error, :busy} -> backoff(state, id, :busy)
        _ -> backoff(state, id, :failure)
      end
    end
  end

  defp backoff(state, id, reason) do
    {prev, _} = Map.get(state.retry, id, {0, false})

    delay =
      case {reason, id} do
        {:busy, {ref, :runtime, key}} -> Lease.retry_after(ref, "runtime:" <> key)
        {:busy, {ref, :worker, key}} -> Lease.retry_after(ref, key)
        _ -> min(60, max(1, prev * 2))
      end

    Process.send_after(self(), {:retry, id}, 1000 * delay + :rand.uniform(300))
    state = put_in(state.retry[id], {delay, reason})

    if reason == :failure do
      metric(:worker_failure, %{count: 1})
      %{state | failures: state.failures + 1}
    else
      state
    end
  end
end
