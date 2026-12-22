defmodule GoodBase.Plugins.Runtime do
  @moduledoc """
  Supervision for node, cluster and account runtimes. The host owns restart and
  shutdown policy. A shared child receives no binding or credentials. Each
  execute, write or effect request must supply an Access.authorize/3 reference and a
  zero-argument continuation. Write callbacks return {:ok, value} or {:error, reason}.
  Execute admits preparation only. Recheck writes and immediate effects separately.
  Account children receive generation, account_id, fence and unary write/effect
  gates like scheduled workers. Effects already sent cannot be recalled. Use
  downstream idempotency keys or enforce the fence at the destination.

  Configure `placements` under this module as a map from {plugin_id, key}
  to :core (default) or :web. Only shared owners can depend on Web. Set
  `startup_timeout_ms` to bound each child factory and startup (default 15 s).
  The package receives `shutdown_ms` and must fit its whole subtree inside it.

  Before deploy and rollback, check the outgoing release as well as the incoming
  release. Set `provider_deadline_ms` to measured termination grace and
  `host_shutdown_ms` to measured time reserved for non-plugin shutdown.
  A shorter provider deadline requires a separately verified drain while
  signaling stays live. A failed drain must abort replacement or rollback.
  Never shorten media timeouts automatically or extend an ownership lease.
  """
  use Supervisor
  alias GoodBase.Plugins.{LifecyclePolicy, Manifest, Registration}

  @doc "Validates the child factory without running package code during admission."
  @spec validate!(Registration.t()) :: :ok
  def validate!(%{kind: :runtime, options: %{scope: scope, supervisor: module}}) do
    Manifest.validate!(
      scope in [:node, :cluster, :account] and Code.ensure_loaded?(module) and
        function_exported?(module, :child_spec, 1),
      "runtime.child_spec"
    )

    opts = Application.get_env(:goodbase, __MODULE__, [])
    timeout = Keyword.get(opts, :startup_timeout_ms, 15_000)

    Manifest.validate!(
      is_integer(timeout) and timeout in 1..4_294_967_295,
      "runtime.startup_timeout_ms"
    )

    :ok
  end

  @doc "Validates per-plugin runtime placements against runtime scopes."
  @spec validate_placements!(GoodBase.Plugins.Catalog.t()) :: :ok
  def validate_placements!(catalog) do
    for row <- Registration.list(catalog, :runtime) do
      placements = Map.get(catalog.by_id[row.plugin_id], :placements, %{})
      Manifest.validate!(is_non_struct_map(placements), "runtime.placements")
      placement = Map.get(placements, row.key, :core)

      Manifest.validate!(
        placement == :core or (placement == :web and row.options.scope != :account),
        "runtime.placement"
      )
    end

    :ok
  end

  @trees %{core: __MODULE__, web: __MODULE__.Web}

  @doc "Starts the selected owners in dependency order. An unplaced tree is empty for manual reconciliation."
  def start_link(opts) do
    with {:ok, _} = result <- Supervisor.start_link(__MODULE__, opts, Keyword.take(opts, [:name])) do
      if opts[:placement], do: :ets.insert(opts[:name], {:booted, true})
      result
    end
  end

  @impl true
  def init(opts) do
    case opts[:placement] do
      nil ->
        Supervisor.init([], strategy: :one_for_one)

      placement ->
        catalog = Keyword.get_lazy(opts, :catalog, &GoodBase.Plugins.catalog/0)

        table =
          :ets.new(Keyword.fetch!(opts, :name), [:named_table, :public, read_concurrency: true])

        Supervisor.init(specs(catalog, placement, table), strategy: :one_for_one)
    end
  end

  @doc "Checks local required children without calling a supervisor, package or database."
  @spec ready?() :: boolean()
  def ready?, do: ready?(GoodBase.Plugins.catalog(), @trees)

  @doc "Checks selected owners in the supplied local supervision trees."
  def ready?(catalog, trees) do
    Enum.all?(trees, fn {placement, table} ->
      Enum.all?(desired(catalog, placement), fn {id, _, policy} ->
        policy.startup != :required or (booted?(table) and live?(table, id))
      end)
    end)
  end

  defp live?(table, id) do
    case :ets.lookup(table, id) do
      [{^id, owner, sup, child}] -> Enum.all?([owner, sup, child], &Process.alive?/1)
      [] -> false
    end
  rescue
    ArgumentError -> false
  end

  @doc "Check the deployment deadline before replacing a release with native runtimes."
  @spec preflight!() :: :ok
  def preflight! do
    check_shutdown!(LifecyclePolicy.max_shutdown_ms())
    :ok
  end

  @doc "Read-only release observation independent of local workload selection."
  def shutdown_ms!(catalog), do: check_shutdown!(LifecyclePolicy.max_shutdown_ms(catalog))

  defp check_shutdown!(owners) do
    opts = Application.get_env(:goodbase, __MODULE__, [])

    if owners > 0 do
      check_deadline!(owners, opts[:provider_deadline_ms], opts[:host_shutdown_ms])

      if Keyword.has_key?(opts, :provider_ceiling_ms) do
        ceiling = opts[:provider_ceiling_ms]

        Manifest.validate!(
          is_integer(ceiling) and opts[:provider_deadline_ms] <= ceiling,
          "runtime.provider_ceiling_ms"
        )
      end

      case :init.get_argument(:shutdown_time) do
        {:ok, [[~c"infinity"]]} ->
          :ok

        {:ok, [[value]]} ->
          check_deadline!(owners, List.to_integer(value), opts[:host_shutdown_ms])

        :error ->
          :ok
      end

      owners + opts[:host_shutdown_ms]
    else
      0
    end
  end

  @doc "Requires measured provider grace for sequential owners and the rest of the release."
  @spec check_deadline!(non_neg_integer(), pos_integer() | nil, pos_integer() | nil) :: :ok
  def check_deadline!(owners, deadline, overhead) do
    Manifest.validate!(
      is_integer(owners) and owners >= 0 and is_integer(overhead) and overhead > 0 and
        is_integer(deadline) and deadline >= owners + overhead,
      "runtime.provider_deadline_ms"
    )

    :ok
  end

  @doc "Run on the outgoing node. The host must quiesce ingress and verify zero active sessions before stop."
  @spec drain_then_stop((-> :ok | {:error, term()}), (-> result)) :: result | {:error, term()}
        when result: term()
  def drain_then_stop(verify_drain, stop) do
    case verify_drain.() do
      :ok -> stop.()
      {:error, _} = failure -> failure
      _ -> {:error, :unverified_drain}
    end
  end

  @doc "Matches the exact workload key frozen at admission, including named workloads."
  def selected?(catalog, policy) do
    is_nil(policy.workload) or MapSet.member?(catalog.selected_workloads, policy.workload)
  end

  defp desired(catalog, placement) do
    for row <- Registration.list(catalog, :runtime),
        row.options.scope in [:node, :cluster],
        plugin = catalog.by_id[row.plugin_id],
        placements = Map.get(plugin, :placements, %{}),
        key = {row.plugin_id, row.key},
        Map.get(placements, row.key, :core) == placement,
        policy =
          Map.get_lazy(catalog.lifecycle, key, fn -> LifecyclePolicy.resolve!(row, %{}) end),
        selected?(catalog, policy) do
      {{row.plugin_id, row.key, plugin.contract_id}, row, policy}
    end
  end

  defp specs(catalog, placement, table) do
    for {id, row, policy} <- desired(catalog, placement) do
      Supervisor.child_spec({__MODULE__.Owner, {id, row, nil, policy, table}},
        id: id,
        restart: :permanent,
        shutdown: policy.owner_shutdown_ms
      )
    end
  end

  @doc "Repairs booted trees only. Web owns its own startup and shutdown."
  def repair(catalog) do
    for {placement, name} <- @trees, booted?(name), reduce: :ok do
      result -> if reconcile(name, catalog, placement) == :ok, do: result, else: :error
    end
  catch
    :exit, _ -> :error
  end

  defp booted?(name) do
    :ets.member(name, :booted)
  rescue
    ArgumentError -> false
  end

  @doc "Replaces changed contracts and repairs missing children in dependency order."
  def reconcile(supervisor, catalog, placement \\ :core) do
    pid = GenServer.whereis(supervisor) || exit(:noproc)

    # A concurrent reselect must not restart a terminated spec before deletion.
    :global.trans(
      {{__MODULE__, pid}, self()},
      fn -> reconcile_tree(pid, catalog, placement) end,
      [node()]
    )
  end

  defp reconcile_tree(supervisor, catalog, placement) do
    desired = specs(catalog, placement, registered_name(supervisor))
    existing = Supervisor.which_children(supervisor)
    wanted = MapSet.new(desired, & &1.id)

    for {id, _, _, _} <- existing, not MapSet.member?(wanted, id) do
      :ok = Supervisor.terminate_child(supervisor, id)
      :ok = Supervisor.delete_child(supervisor, id)
    end

    running = MapSet.new(for {id, pid, _, _} <- existing, pid != :undefined, do: id)

    Enum.reduce(desired, :ok, fn spec, result ->
      if MapSet.member?(running, spec.id) or start(supervisor, spec),
        do: result,
        else: :error
    end)
  end

  defp registered_name(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} -> name
      _ -> nil
    end
  end

  defp start(supervisor, spec) do
    case Supervisor.start_child(supervisor, spec) do
      {:ok, pid} when is_pid(pid) ->
        true

      {:error, :already_present} ->
        match?({:ok, pid} when is_pid(pid), Supervisor.restart_child(supervisor, spec.id))

      _ ->
        false
    end
  end
end

defmodule GoodBase.Plugins.Runtime.Owner do
  @moduledoc false
  use GenServer, restart: :temporary, shutdown: 6500
  alias GoodBase.{Authorization, Repo}
  alias GoodBase.Plugins.{Access, Activation, ClusterLease, Lease, Registration, Store}

  @node_base_ms 100
  @cluster_base_ms 200
  @max_backoff_ms 60_000
  @stable_ms 5_000

  def start_link({id, _, ref, _, _} = args) do
    opts = if ref, do: [name: {:via, Registry, {GoodBase.Plugins.Registry, id}}], else: []
    GenServer.start_link(__MODULE__, args, opts)
  end

  @impl true
  def init({id, row, ref, policy, table}) do
    Process.flag(:trap_exit, true)

    lease =
      cond do
        ref -> Lease
        row.options.scope == :cluster -> ClusterLease
        true -> nil
      end

    state = %{
      id: id,
      row: row,
      policy: policy,
      table: table,
      gate: nil,
      ref: ref,
      lease: lease,
      token: nil,
      supervisor: nil,
      child_ref: nil,
      renew_timer: nil,
      started_at: nil,
      backoff: 0
    }

    start_owner(state)
  end

  defp start_owner(%{lease: Lease} = state) do
    case Lease.claim_runtime(state.ref, state.row) do
      {:ok, token} -> {:ok, %{state | token: token}, {:continue, :start}}
      {:error, reason} -> {:stop, reason}
    end
  end

  defp start_owner(%{lease: ClusterLease} = state) do
    send(self(), :claim)
    {:ok, state}
  end

  defp start_owner(%{policy: %{startup: :required}} = state) do
    case launch(state) do
      {:ok, started} -> {:ok, started}
      :error -> {:stop, :required_runtime_failed}
    end
  end

  defp start_owner(state), do: {:ok, state, {:continue, :start}}

  @impl true
  def handle_info(:claim, %{id: {plugin, key, contract}, lease: ClusterLease, token: nil} = state) do
    case ClusterLease.claim(plugin, key, contract) do
      {:ok, token} ->
        {:noreply, %{state | token: token}, {:continue, :start}}

      _ ->
        Process.send_after(self(), :claim, 2000)
        {:noreply, state}
    end
  end

  def handle_info(:start, %{lease: nil, supervisor: nil} = state) do
    {:noreply, state, {:continue, :start}}
  end

  def handle_info(:renew, %{token: nil} = state), do: {:noreply, state}

  def handle_info(:renew, state) do
    case state.lease.renew(state.token) do
      {:ok, :updated} ->
        timer = Process.send_after(self(), :renew, 10_000)
        {:noreply, %{state | renew_timer: timer, backoff: 0}}

      _ ->
        fail(state, :lost)
    end
  end

  def handle_info({:DOWN, mon, :process, _, _}, %{child_ref: mon} = state),
    do: fail(state, :child_down)

  def handle_info({:EXIT, pid, _}, %{supervisor: pid} = state),
    do: fail(state, :supervisor_down)

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def handle_continue(:start, state) do
    case launch(state) do
      {:ok, started} -> {:noreply, started}
      :error -> fail(state, :start_failed)
    end
  end

  defp launch(state) do
    {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one)
    gate = :ets.new(__MODULE__, [:protected])
    state = %{state | supervisor: sup, gate: gate}

    timeout =
      Application.get_env(:goodbase, GoodBase.Plugins.Runtime, [])
      |> Keyword.get(:startup_timeout_ms, 15_000)

    task = Task.async(fn -> start_owned_child(state) end)

    case Task.yield(task, timeout) do
      {:ok, pid} when is_pid(pid) ->
        if Process.alive?(pid) do
          monitor(pid, state)
        else
          abort(state)
        end

      _ ->
        Task.shutdown(task, :brutal_kill)
        abort(state)
    end
  end

  defp abort(state) do
    :ets.delete(state.gate)
    ref = Process.monitor(state.supervisor)
    Process.exit(state.supervisor, :kill)

    receive do
      {:DOWN, ^ref, _, _, _} -> :error
    end
  end

  defp start_owned_child(state) do
    spec = owned_child(state.row, state.token, state.gate, state.policy.shutdown_ms)

    case Supervisor.start_child(state.supervisor, spec) do
      {:ok, pid} -> pid
      {:ok, pid, _} -> pid
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  defp monitor(pid, state) do
    mon = Process.monitor(pid)
    timer = if state.lease, do: Process.send_after(self(), :renew, 10_000)
    :ets.insert(state.gate, {:child, pid})

    if state.table && state.policy.startup == :required do
      :ets.insert(state.table, {state.id, self(), state.supervisor, pid})
    end

    {:ok,
     %{
       state
       | child_ref: mon,
         renew_timer: timer,
         started_at: System.monotonic_time(:millisecond)
     }}
  end

  defp fail(%{ref: ref} = state, reason) when not is_nil(ref) do
    {:stop, {:shutdown, reason}, state}
  end

  defp fail(state, _reason) do
    state = cleanup(state)
    delay = next_delay(state)
    msg = if state.lease == ClusterLease, do: :claim, else: :start
    Process.send_after(self(), msg, delay)
    {:noreply, %{state | backoff: delay}}
  end

  defp next_delay(state) do
    base = if state.lease == ClusterLease, do: @cluster_base_ms, else: @node_base_ms

    prev =
      if state.started_at && System.monotonic_time(:millisecond) - state.started_at >= @stable_ms,
        do: 0,
        else: state.backoff

    if prev == 0, do: base, else: min(@max_backoff_ms, prev * 2)
  end

  defp revoke(state) do
    if state.gate, do: :ets.delete(state.gate)
    if state.table && state.policy.startup == :required, do: :ets.delete(state.table, state.id)
  end

  defp cleanup(state) do
    revoke(state)
    if state.renew_timer, do: Process.cancel_timer(state.renew_timer)
    if state.child_ref, do: Process.demonitor(state.child_ref, [:flush])
    if state.supervisor && Process.alive?(state.supervisor), do: Supervisor.stop(state.supervisor)
    if state.token && state.lease, do: state.lease.release(state.token)

    %{
      state
      | gate: nil,
        token: nil,
        supervisor: nil,
        child_ref: nil,
        renew_timer: nil,
        started_at: nil
    }
  end

  @impl true
  def terminate(_, state) do
    cleanup(state)
    :ok
  end

  defp owned_child(row, token, gate, timeout) do
    context = Map.put(context(row, token, gate), :shutdown_ms, timeout)

    Supervisor.child_spec({row.options.supervisor, context},
      id: row.key,
      restart: :temporary,
      shutdown: timeout
    )
  end

  defp current(gate) do
    with [{:child, pid}] <- :ets.lookup(gate, :child),
         true <- Process.alive?(pid) do
      :ok
    else
      _ -> {:error, :unavailable}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  defp shared(row, token, gate) do
    %{
      plugin_id: row.plugin_id,
      key: row.key,
      scope: row.options.scope,
      execute: callback(row, :execute, token, gate),
      write: callback(row, :write, token, gate),
      effect: callback(row, :effect, token, gate)
    }
  end

  defp context(%{options: %{scope: :node}} = row, nil, gate) do
    shared(row, nil, gate)
  end

  defp context(%{options: %{scope: :cluster}} = row, token, gate) do
    Map.put(shared(row, token, gate), :fence, token.fence)
  end

  defp context(row, token, gate) do
    ref = token.ref

    %{
      plugin_id: row.plugin_id,
      key: row.key,
      scope: :account,
      account_id: ref.account_id,
      generation: ref.generation,
      fence: token.fence,
      write: fn fun ->
        Store.safe(fn ->
          Repo.transact(fn ->
            with {:ok, _} <- Activation.check(ref, row.capability),
                 :ok <- Lease.verify(token),
                 :ok <- current(gate),
                 do: fun.()
          end)
        end)
      end,
      effect: fn fun ->
        Activation.effect(ref, row.capability, token, fn -> current(gate) end, fun)
      end
    }
  end

  defp authorize(
         plugin,
         op,
         {scope, %Registration{plugin_id: plugin} = row, permission, contract,
          %GoodBase.Hooks.Binding{} = pin} = ref,
         run,
         token,
         gate
       )
       when is_nil(token) or token.contract == contract do
    resource = %{plugin_id: plugin, operation: row.capability, channel: row.kind}

    check = fn ->
      if Access.current?(ref) do
        verify(token, gate)
      else
        {:error, :unavailable}
      end
    end

    transaction = fn fun ->
      Authorization.permission_transaction(scope, permission, resource, fn _ ->
        checked(check, fun)
      end)
    end

    case op do
      :write ->
        transaction.(run)

      :effect ->
        Activation.effect(pin, row.capability, nil, check, fn _ -> run.() end)

      :execute ->
        admit(transaction, run)
    end
  end

  defp authorize(_, _, _, _, _, _), do: {:error, :unavailable}

  defp checked(check, fun), do: with(:ok <- check.(), do: fun.())

  defp admit(transaction, run) do
    with {:ok, :admitted} <- transaction.(fn -> {:ok, :admitted} end), do: run.()
  end

  defp verify(nil, gate), do: current(gate)
  defp verify(token, gate), do: with(:ok <- ClusterLease.verify(token), do: current(gate))

  defp callback(row, operation, token, gate),
    do: fn request, run -> authorize(row.plugin_id, operation, request, run, token, gate) end
end
