defmodule GoodBase.Runtime.Observation.Views do
  @moduledoc """
  One local binding owner per recorder epoch. Cache the handle at attachment.
  Only the authorized control path calls arm and process_id. CUT may read
  live? directly even during open. EMIT calls CUT.claim independently.

  The owner serializes selection through CUT.open, so a second caller cannot
  reserve the same tag during an open. Definite rejections leave it available.
  Retry records point at CUT's authoritative session, even after disconnect.
  """

  use GenServer

  alias GoodBase.Runtime.Contract.Fields
  alias GoodBase.Runtime.Local
  alias GoodBase.Runtime.Observation.{CutContract, Schema}
  alias GoodBase.Runtime.Observation.Views.{Ingress, TabTag}

  @ttl 300_000_000
  @max_collection_ms 300_000
  @max_grace_ms 5000
  @retry_ttl @ttl + (@max_collection_ms + @max_grace_ms) * 1000
  @max_retries 64
  @max_views 256

  @derive {Inspect, only: [:epoch]}
  defstruct [:owner, :runtime_id, :epoch, :ingress, :bindings]
  @opaque t :: %__MODULE__{}
  @type options :: %{
          view: binary(),
          event: binary(),
          ttl_ms: 1000..300_000,
          grace_ms: 0..5000,
          retry_digest: nil | <<_::256>>
        }

  @doc "Start from the enabled generation with STORE's epoch clock and CUT's open/get callbacks."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    if Keyword.get(opts, :enabled) == true and Local.build?() do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  @doc "Fetch the internal epoch handle once, outside any telemetry callback."
  @spec handle(GenServer.server()) :: t()
  def handle(server \\ __MODULE__), do: GenServer.call(server, :handle)

  @doc "Identity of the generation that owns this handle."
  @spec runtime_id(t()) :: binary()
  def runtime_id(%__MODULE__{runtime_id: runtime_id}), do: runtime_id

  @doc "Nonblocking mount hooks. Call stop only after a successful marked root mount."
  @spec callbacks(t()) :: %{
          mount_start: (term() -> binary() | nil),
          mount_stop: (binary(), binary(), binary(), pid() -> :ok | :error)
        }
  def callbacks(%{ingress: ingress}) do
    %{
      mount_start: &Ingress.start(&1, ingress.secret),
      mount_stop: &Ingress.stage(ingress, &1, &2, &3, &4)
    }
  end

  @doc "Resolve an approved tab selector and open it with the authorized CUT context."
  @spec arm(t(), CutContract.context(), binary(), options()) ::
          {:ok, CutContract.session()} | {:error, atom()}
  def arm(handle, ctx, tag, opts) do
    with :ok <- check(handle, ctx),
         {:ok, digest} <- TabTag.digest(tag, handle.ingress.secret),
         true <- valid?(opts, handle.ingress.labels) do
      request = %{
        view: :binary.copy(opts.view),
        event: :binary.copy(opts.event),
        ttl_ms: opts.ttl_ms,
        grace_ms: opts.grace_ms,
        retry_digest: copy_key(opts.retry_digest)
      }

      call(handle, ctx, {:arm, digest, request})
    else
      {:error, _} = error -> error
      _ -> {:error, :unsupported_selector}
    end
  end

  @doc "Return aggregate occupancy and capacity losses without exposing selectors."
  @spec status(t()) :: map() | {:error, :recorder_restarted}
  def status(handle) do
    with size when is_integer(size) <- :ets.info(handle.bindings, :size),
         staged when is_integer(staged) <- :ets.info(handle.ingress.slots, :size) do
      %{bindings: size, staged: staged, rejected: :atomics.get(handle.ingress.counters, 2)}
    else
      _ -> {:error, :recorder_restarted}
    end
  end

  @doc "Check the exact live incarnation without calling the binding owner."
  @spec live?(t(), binary(), binary()) :: boolean()
  def live?(%{epoch: epoch} = handle, epoch, id) do
    Schema.id?(id, "lv_") and is_pid(lookup(handle, id))
  end

  def live?(_, _, _), do: false

  @doc "Confirm a resolved process still belongs to this epoch and live view."
  @spec bound?(t(), binary(), binary(), pid()) :: boolean()
  def bound?(%{epoch: epoch} = handle, epoch, id, pid) when is_pid(pid) do
    Schema.id?(id, "lv_") and Process.alive?(handle.owner) and lookup(handle, id) == pid
  end

  def bound?(_, _, _, _), do: false

  @doc "Issue a P1 process reference on demand and recheck liveness before returning it."
  @spec process_id(t(), CutContract.context(), binary(), (pid() ->
                                                            {:ok, binary()} | {:error, atom()})) ::
          {:ok, binary()} | {:error, atom()}
  def process_id(handle, ctx, id, issue) do
    with :ok <- check(handle, ctx),
         true <- Schema.id?(id, "lv_"),
         pid when is_pid(pid) <- lookup(handle, id),
         {:ok, ref} <- issue.(pid),
         true <- Fields.id?(:process, ref),
         :ok <- check(handle, ctx),
         ^pid <- lookup(handle, id) do
      {:ok, ref}
    else
      {:error, reason} when reason in [:capacity, :busy, :timeout, :recorder_restarted] ->
        {:error, reason}

      _ ->
        {:error, :target_lost}
    end
  catch
    _, _ -> {:error, :unavailable}
  end

  defp lookup(handle, id) do
    case :ets.match_object(handle.bindings, {:_, %{id: id}}) do
      [{_, %{pid: pid, deadline: deadline}}] when is_pid(pid) ->
        if deadline > handle.ingress.now.() and Process.alive?(pid), do: pid

      _ ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  defguardp valid_key(key) when is_nil(key) or (is_binary(key) and byte_size(key) == 32)

  defp valid?(
         %{view: view, event: event, ttl_ms: ttl, grace_ms: grace, retry_digest: key} = opts,
         labels
       )
       when map_size(opts) == 5 and is_binary(view) and byte_size(view) in 1..96 and
              is_binary(event) and
              byte_size(event) in 1..96 and
              ttl in 1000..@max_collection_ms and grace in 0..@max_grace_ms and
              valid_key(key) do
    Ingress.approved?(labels, view, event)
  end

  defp valid?(_, _), do: false
  defp copy_key(nil), do: nil
  defp copy_key(key), do: :binary.copy(key)

  defp check(handle, ctx) do
    cond do
      ctx.epoch != handle.epoch or ctx.runtime_id != handle.runtime_id or
          not Process.alive?(handle.owner) ->
        {:error, :recorder_restarted}

      ctx.deadline_us <= handle.ingress.now.() ->
        {:error, :timeout}

      true ->
        :ok
    end
  end

  defp call(handle, ctx, request) do
    timeout = max(1, ceil((ctx.deadline_us - handle.ingress.now.()) / 1000))

    GenServer.call(
      handle.owner,
      {Map.take(ctx, [:runtime_id, :epoch, :principal, :deadline_us]), request},
      timeout
    )
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :recorder_restarted}
  end

  @impl true
  def init(opts) do
    origin = Keyword.fetch!(opts, :origin_native)

    now =
      Keyword.get(opts, :now, fn ->
        System.convert_time_unit(System.monotonic_time() - origin, :native, :microsecond)
      end)

    handle = %__MODULE__{
      owner: self(),
      runtime_id: Keyword.fetch!(opts, :runtime_id),
      epoch: Keyword.fetch!(opts, :epoch),
      ingress: Ingress.new(Keyword.fetch!(opts, :labels), now),
      bindings: :ets.new(__MODULE__, [:protected, :set])
    }

    Process.send_after(self(), :drain, 10)
    Process.send_after(self(), :sweep, 1000)

    {:ok,
     %{
       handle: handle,
       open: Keyword.fetch!(opts, :open),
       get: Keyword.fetch!(opts, :get),
       target_lost: Keyword.get(opts, :target_lost, fn _ -> :ok end),
       retries: %{},
       capacity: min(Keyword.get(opts, :capacity, @max_views), @max_views)
     }}
  end

  @impl true
  def handle_call(:handle, _, state), do: {:reply, state.handle, state}

  def handle_call({ctx, {:arm, digest, opts}}, _, state) do
    state = sweep(state)
    drain(state)

    case check(state.handle, ctx) do
      :ok -> arm_or_retry(state, ctx, digest, opts)
      error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_info(:drain, state) do
    drain(state)
    Process.send_after(self(), :drain, 10)
    {:noreply, state}
  end

  def handle_info(:sweep, state) do
    Process.send_after(self(), :sweep, 1000)
    {:noreply, sweep(state)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, state) do
    invalidate(state, {:_, %{monitor: ref}}, :lost)
    {:noreply, state}
  end

  defp sweep(state) do
    now = state.handle.ingress.now.()
    table = state.handle.bindings

    for {digest, %{monitor: ref, deadline: deadline}} <- :ets.tab2list(table), deadline <= now do
      if ref, do: Process.demonitor(ref, [:flush])
      :ets.delete(table, digest)
    end

    %{state | retries: Map.reject(state.retries, fn {_, {_, _, deadline}} -> deadline <= now end)}
  end

  defp drain(state) do
    for {_, at, digest, id, view, pid} <- Ingress.drain(state.handle.ingress) do
      register(state, digest, id, view, pid, at + @ttl)
    end
  end

  defp register(state, digest, id, view, pid, deadline) do
    table = state.handle.bindings
    invalidate(state, {:_, %{pid: pid}}, :lost)

    case :ets.lookup(table, digest) do
      [{_, %{state: :ready}}] ->
        invalidate(state, {digest, %{}}, :ambiguous)

      [] ->
        if :ets.info(table, :size) < state.capacity and deadline > state.handle.ingress.now.() do
          entry = %{
            id: id,
            view: view,
            pid: pid,
            monitor: Process.monitor(pid),
            deadline: deadline,
            state: :ready
          }

          :ets.insert(table, {digest, entry})
        else
          Ingress.reject(state.handle.ingress)
        end

      _ ->
        :ok
    end
  end

  defp invalidate(state, pattern, reason) do
    table = state.handle.bindings

    for {digest, entry} <- :ets.match_object(table, pattern) do
      if entry.state == :consumed, do: state.target_lost.(entry.id)
      Process.demonitor(entry.monitor, [:flush])
      :ets.insert(table, {digest, %{entry | pid: nil, monitor: nil, state: reason}})
    end
  end

  defp arm_or_retry(state, ctx, digest, opts) do
    key = if opts.retry_digest, do: {:binary.copy(ctx.principal), opts.retry_digest}

    case Map.get(state.retries, key) do
      {{^digest, ^opts}, {:uncertain, id}, _} ->
        if live?(state.handle, ctx.epoch, id) do
          open(state, ctx, digest, opts, key, id)
        else
          {:reply, {:error, :target_lost}, state}
        end

      {{^digest, ^opts}, id, _} ->
        {:reply, invoke(state.get, ctx, id), state}

      nil when key != nil and map_size(state.retries) >= @max_retries ->
        {:reply, {:error, :capacity}, state}

      nil ->
        reserve(state, ctx, digest, opts, key)

      _ ->
        {:reply, {:error, :key_conflict}, state}
    end
  end

  defp reserve(state, ctx, digest, %{view: view} = opts, key) do
    case :ets.lookup(state.handle.bindings, digest) do
      [{_, %{state: :ambiguous}}] ->
        {:reply, {:error, :target_ambiguous}, state}

      [{_, %{state: :lost}}] ->
        {:reply, {:error, :target_lost}, state}

      [{_, %{state: :consumed}}] ->
        {:reply, {:error, :target_busy}, state}

      [{_, %{id: id, view: ^view, state: :ready}}] ->
        if live?(state.handle, ctx.epoch, id) do
          open(state, ctx, digest, opts, key, id)
        else
          {:reply, {:error, :target_lost}, state}
        end

      _ ->
        {:reply, {:error, :target_not_found}, state}
    end
  end

  defp open(state, ctx, digest, opts, key, id) do
    request = %{
      selector: %{view_id: id, view: opts.view, event: opts.event},
      ttl_ms: opts.ttl_ms,
      grace_ms: opts.grace_ms,
      retry_digest: opts.retry_digest
    }

    [{_, entry}] = :ets.lookup(state.handle.bindings, digest)
    now = state.handle.ingress.now.()

    case invoke(state.open, ctx, request) do
      {:ok, %{cut: %{observation_id: observation_id}}} = result ->
        :ets.insert(
          state.handle.bindings,
          {digest, %{entry | deadline: now + @ttl, state: :consumed}}
        )

        retry = {{digest, opts}, observation_id, now + @retry_ttl}
        {:reply, result, remember(state, key, retry)}

      {:error, reason} = result
      when reason in [
             :busy,
             :capacity,
             :target_busy,
             :key_conflict,
             :target_lost,
             :recorder_restarted
           ] ->
        {:reply, result, state}

      _ ->
        :ets.insert(state.handle.bindings, {digest, %{entry | state: :consumed}})
        retry = {{digest, opts}, {:uncertain, id}, now + @ttl}
        {:reply, {:error, :unavailable}, remember(state, key, retry)}
    end
  end

  defp remember(state, nil, _), do: state
  defp remember(state, key, retry), do: %{state | retries: Map.put(state.retries, key, retry)}

  defp invoke(fun, ctx, arg) do
    fun.(ctx, arg)
  catch
    _, _ -> {:error, :unavailable}
  end
end
