defmodule GoodBase.Runtime.Observation.Store.Ingress do
  @moduledoc """
  Generation-owned slots and fixed counters. The ticket orders visible inserts
  only. No producer holds a reservation while it projects an event.
  """

  alias GoodBase.Runtime.Observation.Event

  @families ~w(http lv domain job db async render equality all)a
  @losses ~w(ingress_busy oversize projection context_lost mapping_lost handler_down
             pending_ingress root_start_missing open_span parent_missing
             reconciliation_incomplete enqueue_unknown source_disabled prehistory_unknown)a
  @indices for(f <- @families, l <- @losses, do: {f, l}) |> Enum.with_index(1) |> Map.new()

  @doc "Creates a fresh recorder epoch with 1 to 512 staging slots and an optional trace sink."
  def new(capacity, sink) when capacity in 1..512 do
    %{
      epoch: "ep_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
      origin_native: System.monotonic_time(),
      anchor_utc: DateTime.utc_now(),
      slots: :ets.new(__MODULE__, [:public, :set, write_concurrency: true]),
      capacity: capacity,
      ticket: :atomics.new(1, signed: false),
      counters: :counters.new(map_size(@indices), [:atomics]),
      sink: sink
    }
  end

  @doc "Increments a known family and reason counter or reports a stale recorder handle."
  def record_loss(handle, family, reason) do
    if :ets.info(handle.slots, :owner) == :undefined do
      {:error, :recorder_restarted}
    else
      :counters.add(handle.counters, Map.fetch!(@indices, {family, reason}), 1)
    end
  end

  @doc "Returns nonzero loss counts keyed by `{family, reason}` for this recorder epoch."
  def losses(handle) do
    for {key, index} <- @indices,
        value = :counters.get(handle.counters, index),
        value > 0,
        into: %{},
        do: {key, value}
  end

  @doc """
  Probes up to eight slots without waiting. Pass `nil` for a public row or an admitted
  credit for a trace point. Only public rows count contention as ingress loss.
  """
  def insert(handle, row, credit) do
    ticket = :atomics.add_get(handle.ticket, 1, 1)
    probe(handle, {ticket, row, credit}, rem(ticket, handle.capacity), min(8, handle.capacity))
  rescue
    ArgumentError -> {:error, :recorder_restarted}
  end

  defp probe(handle, {_, row, nil}, _, 0) do
    with :ok <- record_loss(handle, family(row), :ingress_busy), do: {:error, :ingress_busy}
  end

  defp probe(_, _, _, 0), do: {:error, :sink_backpressure}

  defp probe(handle, item, slot, attempts) do
    if :ets.insert_new(handle.slots, {slot, item}) do
      :ok
    else
      probe(handle, item, rem(slot + 1, handle.capacity), attempts - 1)
    end
  end

  @doc "Lists up to 128 visible `{ticket, slot}` pairs in ticket order without removing rows."
  def batch(handle) do
    :ets.select(handle.slots, [{{:"$1", {:"$2", :_, :_}}, [], [{{:"$2", :"$1"}}]}])
    |> Enum.sort()
    |> Enum.take(128)
  end

  defp family(%Event{payload: %{"kind" => kind}}) do
    case kind do
      kind when kind in ["lv.render", "lv.component_update"] -> :render
      "lv." <> _ -> :lv
      "http." <> _ -> :http
      "domain." <> _ -> :domain
      "job." <> _ -> :job
      "db." <> _ -> :db
      "async." <> _ -> :async
      _ -> :all
    end
  end
end
