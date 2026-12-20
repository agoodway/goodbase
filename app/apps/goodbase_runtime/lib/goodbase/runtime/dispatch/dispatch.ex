defmodule GoodBase.Runtime.Dispatch do
  @moduledoc """
  Shared local admission and cancellation for a supervised generation.

  Start after Identity, ProcessRefs and Catalog. Supply :inspection and :catalog
  handlers of arity three, :component_count of arity zero, :identify of arity
  one and :resolve of arity two (context, handle). :name and :identity select
  local registered names for isolated generations. Feature modules are supplied by
  trusted startup only. Revocation lasts until the generation is replaced.
  """

  use GenServer

  alias GoodBase.Runtime
  alias GoodBase.Runtime.Contract.Envelope
  alias GoodBase.Runtime.Contract.Request
  alias GoodBase.Runtime.Dispatch.Registry
  alias GoodBase.Runtime.Identity

  @slots 4
  @projection_reserve_ms 5
  @heap %{size: 1_000_000, kill: true, error_logger: false}
  # A sealed read can hold 8 MiB of encoded events. On the BEAM the decoded
  # rows, pairing indexes and GC copies share this per-worker word budget.
  @analysis_heap %{@heap | size: 8 * 1024 * 1024}

  @doc "Start one admission controller with trusted callback bindings."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))
  end

  @doc "Cancel all work and deny subsequent calls for this generation."
  @spec revoke(atom()) :: :ok
  def revoke(name \\ __MODULE__), do: GenServer.call(name, :revoke)

  @doc "In-VM adapter for an explicitly named generation."
  @spec request(atom(), term(), term(), term()) :: Runtime.result()
  def request(name, op, params, options \\ []) do
    dispatch(name, :in_vm, op, &Request.local(op, params, options, &1))
  end

  @doc "Local listener adapter for an explicitly named generation."
  @spec dispatch_local(atom(), term()) :: Runtime.result()
  def dispatch_local(name, request) do
    op = if is_map(request), do: Map.get(request, "operation")
    dispatch(name, :same_uid, op, &Request.validate(request, &1))
  end

  defp dispatch(name, principal, op, validate) do
    start = now()

    meta = %{
      captured_at: DateTime.to_iso8601(DateTime.utc_now(:millisecond)),
      started: start,
      worktree_id: nil,
      runtime_id: nil
    }

    case generation(name) do
      {:ok, pid, identity} ->
        meta = Map.merge(meta, Map.take(identity, [:worktree_id, :runtime_id, :features]))

        case validate.(identity) do
          {:ok, request} -> submit(pid, principal, request, meta)
          {:error, code} -> failure(op, meta, code)
        end

      :disabled ->
        failure(op, meta, :disabled)
    end
  end

  defp generation(name) do
    case :ets.lookup(name, :generation) do
      [{:generation, pid, identity}] -> {:ok, pid, identity}
      _ -> :disabled
    end
  rescue
    ArgumentError -> :disabled
  end

  defp submit(pid, principal, request, meta) do
    deadline = Request.deadline(request, meta.started, 1000)

    job = %{
      principal: principal,
      request: request,
      op: request["operation"],
      meta: meta,
      deadline: deadline
    }

    GenServer.call(pid, {:run, job}, max(0, deadline - now()))
  catch
    :exit, {:timeout, _} -> failure(request["operation"], meta, :timeout)
    :exit, _ -> failure(request["operation"], meta, :stale_instance)
  end

  @impl true
  def init(options) do
    identity_name = Keyword.get(options, :identity, Identity)

    with {:ok, identity} <- Identity.current(identity_name),
         {:ok, registry} <- Registry.new(options) do
      Process.flag(:trap_exit, true)
      table = :ets.new(Keyword.get(options, :name, __MODULE__), [:named_table, :protected])
      :ets.insert(table, {:generation, self(), Map.put(identity, :features, registry.features)})
      {:ok, %{identity: identity, identity_name: identity_name, registry: registry, jobs: %{}}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:revoke, _from, state) do
    for pid <- Map.keys(state.jobs), do: Process.exit(pid, :kill)
    {:reply, :ok, put_in(state.registry.grants, MapSet.new())}
  end

  def handle_call({:run, job}, {caller, _} = from, state) do
    with :ok <- authorize(state, job),
         true <- map_size(state.jobs) < @slots do
      owner = self()
      %{registry: registry, identity: identity} = state
      monitor = Process.monitor(caller)
      run = fn -> send(owner, {:result, self(), monitor, execute(registry, identity, job)}) end
      pid = :erlang.spawn_opt(run, [:link, max_heap_size: heap_limit(job.op)])
      timer = Process.send_after(owner, {:expire, pid}, job.deadline, abs: true)

      job =
        Map.merge(job, %{from: from, monitor: monitor, timer: timer, result: nil})

      {:noreply, put_in(state.jobs[pid], job)}
    else
      false -> {:reply, failure(job.op, job.meta, :busy), state}
      {:error, reason} -> {:reply, failure(job.op, job.meta, reason), state}
    end
  end

  defp heap_limit(op) when op in ["diagnose", "verify.sample"], do: @analysis_heap
  defp heap_limit("trace.read"), do: %{@heap | size: 2 * 1024 * 1024}
  defp heap_limit(_), do: @heap

  defp authorize(state, job) do
    cond do
      Identity.current(state.identity_name) != {:ok, state.identity} -> {:error, :stale_instance}
      job.deadline <= now() -> {:error, :timeout}
      true -> Registry.authorize(state.registry, job.op)
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state) do
    for {pid, %{monitor: ^ref}} <- state.jobs, do: Process.exit(pid, :kill)
    {:noreply, state}
  end

  def handle_info({:expire, pid}, state) do
    if Map.has_key?(state.jobs, pid), do: Process.exit(pid, :kill)
    {:noreply, state}
  end

  def handle_info({:result, pid, ref, result}, state) do
    case state.jobs[pid] do
      %{monitor: ^ref} -> {:noreply, put_in(state.jobs[pid].result, result)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:EXIT, pid, _reason}, state) do
    {job, jobs} = Map.pop(state.jobs, pid)

    if job do
      Process.cancel_timer(job.timer)
      Process.demonitor(job.monitor, [:flush])
      GenServer.reply(job.from, release(state, job))
    end

    {:noreply, %{state | jobs: jobs}}
  end

  @impl true
  def terminate(_reason, state) do
    for pid <- Map.keys(state.jobs), do: Process.exit(pid, :kill)
    :ok
  end

  defp release(state, job) do
    case authorize(state, job) do
      :ok -> job.result || failure(job.op, job.meta, :internal)
      {:error, code} -> failure(job.op, job.meta, code)
    end
  end

  defp execute(registry, identity, job) do
    reserve = min(@projection_reserve_ms, div(job.request["budget_ms"], 10))

    # A hot recompile cannot retroactively identify this generation's observations.
    identity =
      if identity.build_id && identity.build_id != Runtime.Diagnostics.build_id(),
        do: %{identity | build_id: nil},
        else: identity

    context = %{
      identity: identity,
      deadline_ms: job.deadline - reserve,
      profile: :dev_local,
      principal: job.principal
    }

    case Registry.run(registry, context, job.op, job.request["params"]) do
      {:ok, data, gaps} -> Envelope.success(job.request, metadata(job.meta), data, gaps)
      {:error, code} when is_atom(code) -> failure(job.op, job.meta, code)
      _ -> failure(job.op, job.meta, :invalid_projection)
    end
  catch
    _, _ -> failure(job.op, job.meta, :internal)
  end

  defp failure(op, meta, code), do: Envelope.failure(op, metadata(meta), code)
  defp metadata(meta), do: Map.put(meta, :duration_ms, now() - meta.started)
  defp now, do: System.monotonic_time(:millisecond)
end
