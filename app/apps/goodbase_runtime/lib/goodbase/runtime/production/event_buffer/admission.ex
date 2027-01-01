defmodule GoodBase.Runtime.Production.EventBuffer.Admission do
  @moduledoc """
  Local generation handles. Only the writer publishes bindings. Producers
  never call the lease server, wait on the writer or send event messages.
  """

  alias GoodBase.Runtime.Observation.Store.Ingress
  alias GoodBase.Runtime.Production.{Fields, Policy, RateWindow}
  alias GoodBase.Runtime.Production.EventBuffer.Projection

  @reasons ~w(rate_limit ingress_busy oversize projection capacity duplicate unconfirmed late
              expired eviction context_lost handler_down overload sampling)a
  @index @reasons |> Enum.with_index(2) |> Map.new()

  @typep token :: {:ets.tid(), reference()}
  @typep gate :: {:closed | :probe, (-> boolean())}

  @doc "Monitor a tenant lease and allocate its generation-local rate and loss counters."
  @spec new(map(), binary(), pid(), map()) :: map()
  def new(state, id, lease, aliases) do
    %{
      account_id: id,
      deployment: state.pin.deployment,
      runtime_id: state.runtime_id,
      epoch: state.ingress.epoch,
      ingress: state.ingress,
      lease: lease,
      bindings: state.bindings,
      ref: Process.monitor(lease),
      aliases: aliases,
      limits: Policy.limits(state.policy),
      clock: state.clock,
      losses: :counters.new(map_size(@index) + 1, [:atomics]),
      fence: :atomics.new(1, []),
      rate: :atomics.new(1, []),
      node_rate: state.rate
    }
  end

  @doc "Match the live binding and reserve capacity before invoking the projection producer."
  @spec stage(token(), map(), (-> map())) :: :ok | {:error, atom()}
  def stage(binding, context, producer),
    do: stage(binding, context, producer, {:closed, fn -> true end})

  @doc "Charge probe losses to this lease and fence projections racing a collector trip."
  @spec stage(token(), map(), (-> map()), gate()) :: :ok | {:error, atom()}
  def stage(binding, context, producer, gate) do
    with {:ok, handle} <- resolve(binding, context),
         %{root_id: root} <- context do
      admit(handle, root, producer, gate)
    end
  rescue
    ArgumentError -> {:error, :unbound}
  end

  @doc "Account for a missing event only when its original tenant binding still resolves."
  @spec record_loss(token(), map(), atom()) :: :ok | {:error, :unbound}
  def record_loss(binding, context, reason)
      when reason in [:projection, :context_lost, :handler_down, :overload, :sampling] do
    with {:ok, handle} <- resolve(binding, context) do
      drop(handle, reason)
      :ok
    end
  end

  @doc "Discard only this live binding's staged rows, charging exactly the number removed."
  @spec shed(token(), map()) :: :ok | {:error, :unbound}
  def shed(binding, context) do
    with {:ok, handle} <- resolve(binding, context) do
      :atomics.add(handle.fence, 1, 1)
      pattern = {:_, {:_, :_, {handle.ref, :_, :_}}}
      count = :ets.select_delete(handle.ingress.slots, [{pattern, [], [true]}])
      :counters.add(handle.losses, 1, count)
      removed(handle, :overload, count)
    end
  rescue
    ArgumentError -> {:error, :unbound}
  end

  defp resolve(
         {table, ref},
         %{
           account_id: id,
           deployment: deployment,
           runtime_id: runtime,
           epoch: epoch,
           root_id: root
         } = context
       )
       when map_size(context) == 5 do
    case :ets.lookup(table, ref) do
      [
        {^ref,
         %{account_id: ^id, deployment: ^deployment, runtime_id: ^runtime, epoch: ^epoch} = handle}
      ] ->
        if Process.alive?(handle.lease) and Fields.id?(root, "root_"),
          do: {:ok, handle},
          else: {:error, :unbound}

      _ ->
        {:error, :unbound}
    end
  rescue
    ArgumentError -> {:error, :unbound}
  end

  defp resolve(_, _), do: {:error, :unbound}

  defp admit(handle, root, producer, {mode, active?}) do
    now = handle.clock.()
    before = {total(handle), :atomics.get(handle.fence, 1)}

    with true <- allowed?(handle, div(now, 1_000_000), mode),
         {:ok, row} <- Projection.project(handle, root, producer),
         :ok <- enqueue(handle, row, before, now, active?) do
      :ok
    else
      false -> drop(handle, if(mode == :probe, do: :sampling, else: :rate_limit))
      {:error, :overload} = error -> error
      {:error, :sink_backpressure} -> drop(handle, :ingress_busy)
      {:error, reason} when reason in [:oversize, :projection] -> drop(handle, reason)
      _ -> {:error, :unbound}
    end
  end

  defp enqueue(handle, row, before, now, active?) do
    cond do
      row.bytes > handle.limits.event_bytes -> {:error, :oversize}
      not live?(handle) -> {:error, :unbound}
      not active?.() -> drop(handle, :overload)
      true -> insert(handle, row, {handle.ref, before, now}, active?)
    end
  end

  defp live?(handle) do
    Process.alive?(handle.lease) and :ets.member(handle.bindings, handle.ref)
  end

  defp insert(handle, row, credit, active?) do
    with :ok <- Ingress.insert(handle.ingress, row, credit) do
      cond do
        not live?(handle) ->
          :ets.match_delete(handle.ingress.slots, {:_, {:_, :_, {handle.ref, :_, :_}}})
          {:error, :unbound}

        not active?.() ->
          rollback(handle, row, credit)

        true ->
          :ok
      end
    end
  end

  defp rollback(handle, row, credit) do
    pattern = {:_, {:_, %{payload: %{"event_id" => row.payload["event_id"]}}, credit}}

    if :ets.select_delete(handle.ingress.slots, [{pattern, [], [true]}]) > 0,
      do: drop(handle, :overload),
      else: {:error, :overload}
  end

  defp allowed?(handle, second, mode) do
    divisor = if mode == :probe, do: 2, else: 1
    account = div(handle.limits.account_events_per_second, divisor)
    node = div(handle.limits.node_events_per_second, divisor)

    RateWindow.take(handle.rate, 1, second, account) and
      RateWindow.take(handle.node_rate, 1, second, node)
  end

  @doc "Count one rejected event in both the admission total and its reason bucket."
  @spec drop(map(), atom()) :: {:error, atom()}
  def drop(handle, reason) do
    :counters.add(handle.losses, 1, 1)
    :counters.add(handle.losses, Map.fetch!(@index, reason), 1)
    {:error, reason}
  end

  @doc "Count discarded history rows separately from ingress rejections."
  @spec removed(map(), atom(), non_neg_integer()) :: :ok
  def removed(handle, reason, count) when count > 0,
    do: :counters.add(handle.losses, Map.fetch!(@index, reason), count)

  def removed(_, _, 0), do: :ok

  @doc "Read the cumulative rejection count for a before-and-after coverage check."
  @spec total(map()) :: integer()
  def total(handle), do: :counters.get(handle.losses, 1)

  @doc "Return nonzero reason counts for this tenant and lease generation."
  @spec losses(map()) :: map()
  def losses(handle) do
    for {reason, index} <- @index,
        n = :counters.get(handle.losses, index),
        n > 0,
        into: %{},
        do: {reason, n}
  end
end
