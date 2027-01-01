defmodule GoodBase.Runtime.Production.Reads do
  @moduledoc """
  Trusted production read composition. Start once per boot, after EventBuffer.
  Only the ingress process sees the authenticated caller. No handler sends bytes.
  RELEASE renews this boot with heartbeat/2 every Directory.heartbeat_ms/0.
  """
  use GenServer

  alias GoodBase.Runtime.Production.Access.{Gate, Lease}
  alias GoodBase.Runtime.Production.{Audit, Directory, Fields, OperationFilters, Policy}
  alias GoodBase.Runtime.Production.Directory.{Forward, Storage}
  alias GoodBase.Runtime.Production.Reads.{Admission, Discovery, Envelope, Live, Principal}

  @doc "Bind a writer, policy, boot, release, independent cursor secret and optional trusted adapters."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Renew only this boot's registration under its current collection lease."
  @spec heartbeat(pid(), pid()) :: :ok | {:error, atom()}
  def heartbeat(server, lease) do
    state = GenServer.call(server, :config)

    with true <- Process.alive?(state.buffer),
         true <- Lease.valid?(lease, Policy.pin(state.policy)),
         :ok <- Directory.heartbeat(directory(state, lease)) do
      GenServer.call(server, {:registered, lease})
    else
      false -> {:error, :forbidden}
      error -> error
    end
  catch
    _, _ -> {:error, :store_unavailable}
  end

  @doc "Run a single authenticated read, including both ledger commits and final authorization."
  @spec read(pid(), Gate.caller(), Gate.request(), map()) :: Gate.result()
  def read(server, caller, request, args) do
    start = System.monotonic_time(:millisecond)
    state = GenServer.call(server, :config, 100)
    sources = %{pin: state.pin, now: state.now}
    deadline = start + state.limits.read_ms
    ref = make_ref()

    result =
      try do
        Audit.read(state.policy, caller, request, sources, fn grant, id ->
          with :ok <- GenServer.call(server, {:checkout, ref}, 100),
               {:ok, slot} <- Admission.acquire(grant, state.limits) do
            Process.put(ref, slot)
            req = %{request_id: id, params: args, now: state.now.(), start: start}
            run(state, grant, req, deadline)
          end
        end)
      after
        if slot = Process.delete(ref), do: Admission.release(slot)
        GenServer.cast(server, {:release, ref})
      end

    if expired?(deadline), do: {:error, :deadline}, else: result
  catch
    _, _ -> {:error, :store_unavailable}
  end

  @doc "Single-hop target entry for an explicitly configured authenticated encrypted transport."
  @spec accept(pid(), map()) :: map() | {:error, atom()}
  def accept(server, packet) do
    ref = make_ref()

    with :ok <- GenServer.call(server, {:checkout, ref}, 100) do
      try do
        state = GenServer.call(server, :config)
        Directory.accept(directory(state), packet)
      after
        GenServer.cast(server, {:release, ref})
      end
    end
  catch
    _, _ -> {:error, :node_unavailable}
  end

  @impl true
  def init(opts) do
    with {:ok, policy} <- Policy.fetch(opts),
         true <- is_pid(opts[:buffer]) and node(opts[:buffer]) == node(),
         true <- Fields.id?(opts[:runtime_id], "ri_") and Fields.label?(opts[:release_id]),
         <<_::256>> <- opts[:cursor_key],
         true <- is_nil(opts[:transport]) or Forward.enabled?(opts[:transport]),
         true <- adapters?(opts) do
      deployment = Policy.pin(policy).deployment

      config = %{
        server: self(),
        policy: policy,
        buffer: opts[:buffer],
        limits: Policy.limits(policy),
        runtime_id: opts[:runtime_id],
        release_id: opts[:release_id],
        cursor_key: opts[:cursor_key],
        transport: opts[:transport],
        incidents: opts[:incidents],
        sink_available?: opts[:sink_available?] || fn _ -> false end,
        rule_enabled?: opts[:rule_enabled?] || fn _, _ -> false end,
        now: opts[:now] || (&DateTime.utc_now/0),
        pin: opts[:pin] || fn -> Storage.pin(deployment) end,
        principal: opts[:principal] || (&Principal.resolve/1)
      }

      {:ok, %{config: config, lease: nil, busy: %{}}}
    else
      _ -> {:stop, :invalid_configuration}
    end
  end

  defp adapters?(opts) do
    Enum.all?(
      [now: 0, pin: 0, principal: 1, incidents: 2, rule_enabled?: 2, sink_available?: 1],
      fn {name, arity} ->
        is_nil(opts[name]) or is_function(opts[name], arity)
      end
    )
  end

  @impl true
  def handle_call(:config, _, state), do: {:reply, state.config, state}

  def handle_call({:registered, lease}, _, state), do: {:reply, :ok, %{state | lease: lease}}
  def handle_call(:lease, _, state), do: {:reply, state.lease, state}

  def handle_call({:checkout, ref}, {pid, _}, state) do
    if map_size(state.busy) < state.config.limits.node_reads do
      {:reply, :ok, put_in(state.busy[ref], Process.monitor(pid))}
    else
      {:reply, {:error, :rate_limited}, state}
    end
  end

  @impl true
  def handle_cast({:release, ref}, state) do
    {monitor, busy} = Map.pop(state.busy, ref)
    if monitor, do: Process.demonitor(monitor, [:flush])
    {:noreply, %{state | busy: busy}}
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _, _}, state),
    do: {:noreply, %{state | busy: Map.reject(state.busy, fn {_, m} -> m == monitor end)}}

  @impl true
  def format_status(status), do: Map.new(status, fn {key, _} -> {key, :redacted} end)

  defp directory(state, lease \\ nil) do
    store = Storage.callbacks(state.runtime_id, state.release_id, lease)

    list = fn scope, target, limit ->
      with {:ok, rows} <- store.list.(scope, target, limit) do
        {:ok, Enum.filter(rows, &serving?(state, &1))}
      end
    end

    fetch = fn scope, boot -> check_registration(state, store.fetch.(scope, boot)) end

    %Directory{
      runtime_id: state.runtime_id,
      release_id: state.release_id,
      policy: state.policy,
      active: state.pin,
      principal: state.principal,
      store: %{store | list: list, fetch: fetch},
      clock: state.now,
      transport: state.transport,
      read: &Live.read(state, &1, &2)
    }
  end

  defp check_registration(state, {:ok, row}) do
    if serving?(state, row), do: {:ok, row}, else: :not_found
  end

  defp check_registration(_, error), do: error

  defp serving?(%{runtime_id: boot} = state, %{runtime_id: boot} = row) do
    lease = GenServer.call(state.server, :lease, 100)
    Process.alive?(state.buffer) and Lease.valid?(lease, row.policy)
  end

  defp serving?(_, _), do: true

  defp run(state, grant, request, deadline) do
    with false <- expired?(deadline),
         timeout = min(state.limits.node_ms, deadline - System.monotonic_time(:millisecond)),
         {:ok, envelope, summary} <-
           bounded(fn -> dispatch(state, grant, request) end, max(timeout, 0)),
         {:ok, bytes} <- Envelope.size(envelope, state.policy),
         false <- expired?(deadline) do
      status = if envelope["status"] == "complete", do: :complete, else: :partial
      {:ok, status, envelope, Map.put(summary, :bytes, bytes)}
    else
      true -> {:error, :deadline}
      error -> error
    end
  end

  defp expired?(deadline), do: System.monotonic_time(:millisecond) >= deadline

  defp dispatch(state, %{binding: %{operation: op}} = grant, request)
       when op in [:incident, :incidents, :operation_examples] do
    with :ok <- incident_args(op, request),
         callback when is_function(callback, 2) <- state.incidents,
         {:ok, %{coverage: %{"scope" => "production_incident"}, summary: summary} = result} <-
           callback.(grant, request.params),
         true <- matches?(op, request.params, result) do
      {:ok, Envelope.build(grant, request, result), summary}
    else
      {:error, _} = error -> error
      _ -> {:error, :store_unavailable}
    end
  end

  defp dispatch(state, grant, request) do
    dir = directory(state)

    result =
      if grant.binding.operation == :nodes,
        do: Discovery.read(dir, grant, request, state),
        else: Directory.route(dir, grant, request.request_id, request.params)

    with {:ok, envelope} <- result, do: {:ok, envelope, Envelope.summary(envelope)}
  end

  defp matches?(:incident, %{"id" => id}, %{
         data: %{"incident_id" => id},
         summary: %{incident_id: id},
         next_cursor: nil
       }),
       do: true

  defp matches?(:incidents, args, %{data: %{"incidents" => rows}}) when is_list(rows) do
    length(rows) <= Map.get(args, "limit", 10) and
      Enum.all?(rows, fn row ->
        Fields.id?(row["incident_id"], "inc_") and
          Map.get(args, "action", row["action"]) == row["action"] and
          Map.get(args, "occurrence", row["attachment"]["occurrence_id"]) ==
            row["attachment"]["occurrence_id"]
      end)
  end

  defp matches?(:operation_examples, args, %{data: %{"requested" => window, "examples" => rows}})
       when is_list(rows) do
    window == [args["from"], args["to"]] and length(rows) <= Map.get(args, "limit", 10) and
      Enum.all?(rows, fn row ->
        found = row["operation"]

        Fields.id?(row["incident_id"], "inc_") and found["name"] == args["operation"] and
          Integer.to_string(found["revision"]) == args["revision"] and
          Map.get(args, "build", found["build_id"]) == found["build_id"] and
          Map.get(args, "outcome", found["outcome"]) == found["outcome"]
      end)
  end

  defp matches?(_, _, _), do: false

  defp incident_args(:operation_examples, request) do
    with {:ok, _} <- OperationFilters.parse(request.params, request.now), do: :ok
  end

  defp incident_args(:incident, %{params: %{"id" => id} = args}) when map_size(args) == 1 do
    if Fields.id?(id, "inc_"), do: :ok, else: {:error, :invalid_request}
  end

  defp incident_args(:incidents, %{params: args}) when is_map(args) and map_size(args) <= 4 do
    if Enum.all?(args, &filter?/1), do: :ok, else: {:error, :invalid_request}
  end

  defp incident_args(_, _), do: {:error, :invalid_request}

  defp filter?({"action", value}), do: Fields.label?(value)
  defp filter?({"occurrence", value}), do: Fields.uuid?(value)
  defp filter?({"limit", value}), do: value in 1..25

  defp filter?({"cursor", value}) when is_binary(value) and byte_size(value) in 1..2048,
    do: Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, value)

  defp filter?(_), do: false

  defp bounded(fun, timeout) do
    reply = Process.alias([:reply])

    {pid, ref} =
      spawn_monitor(fn ->
        {:ok, timer} = :timer.kill_after(timeout)
        result = safe_read(fun)
        :timer.cancel(timer)
        send(reply, {reply, result})
      end)

    receive do
      {^reply, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, _, _} ->
        Process.unalias(reply)
        {:error, :deadline}
    after
      timeout ->
        Process.unalias(reply)
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        {:error, :deadline}
    end
  end

  defp safe_read(fun) do
    fun.()
  catch
    _, _ -> {:error, :store_unavailable}
  end
end
