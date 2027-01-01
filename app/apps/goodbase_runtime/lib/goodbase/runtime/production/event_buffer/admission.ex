defmodule GoodBase.Runtime.Production.EventBuffer.Admission do
  @moduledoc """
  Local generation handles. Producers never call the lease server, wait on the
  writer or send it event messages.

  An account's binding appears with its first event. The producer allocates the
  counters and publishes them with one atomic insert, so concurrent first events
  share the winner's binding. Then it tells the writer once, without waiting. The
  writer builds the history itself. Settings shared by many accounts are stored
  once, so an idle binding holds only its own counters.

  The writer closes an idle binding through its rate slot, which every event and
  every loss must use first. A producer that finds it closed gets `:evicted` and
  binds again, so no event or loss can land on a binding that no reader sees.
  """

  alias GoodBase.Runtime.Observation.Store.Ingress
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.EventBuffer.Draft
  alias GoodBase.Runtime.Production.{Fields, OperationDetail, Policy, RateWindow}

  @reasons ~w(rate_limit ingress_busy oversize projection capacity duplicate unconfirmed late
              expired eviction context_lost handler_down overload sampling)a
  @index @reasons |> Enum.with_index(2) |> Map.new()
  @slots map_size(@index) + 1
  # Breaker counters belong to the node, so they outlive every binding.
  @rejected_overload 1
  @rejected_sampling 2
  @rows_shed 3
  # Slots of one account's rate reference.
  @rate 1
  @probe 2
  @never -4_611_686_018_427_387_904

  @typep gate :: {:closed | :probe, (-> boolean())}
  @typedoc "One account's counters with the settings and node references it shares."
  @type handle :: map()
  @typedoc "The node references that bindings share, kept by the writer and the collector."
  @type node_state :: %{
          fence: :atomics.atomics_ref(),
          outage: :atomics.atomics_ref(),
          rate: :atomics.atomics_ref(),
          rejected: :counters.counters_ref()
        }

  @doc "Allocate the counters that every binding of one writer shares."
  @spec node_state() :: node_state()
  def node_state do
    outage = :atomics.new(1, [])
    :atomics.put(outage, 1, @never)

    %{
      fence: :atomics.new(1, []),
      outage: outage,
      rate: :atomics.new(1, []),
      rejected: :counters.new(3, [:atomics])
    }
  end

  @doc "Everything a binding with these policy settings has before it belongs to an account."
  @spec shared(map(), :all | binary(), map()) :: handle()
  def shared(state, key, settings) do
    %{
      settings: key,
      account_id: nil,
      ref: nil,
      losses: nil,
      rate: nil,
      deployment: state.pin.deployment,
      runtime_id: state.runtime_id,
      epoch: state.ingress.epoch,
      anchor_us: DateTime.to_unix(state.ingress.anchor_utc, :microsecond),
      ingress: state.ingress,
      bindings: state.bindings,
      writer: self(),
      watch: state.watch,
      failure: Enum.any?(settings.rules, &(&1.link == :existing)),
      limits: Policy.limits(state.policy),
      clock: state.clock,
      node: state.node
    }
  end

  @doc """
  Let producers bind accounts with these settings. Each page event the policy names
  gets a row of its own, so an event reads one row however many units are captured.
  """
  @spec publish(handle(), map()) :: true
  def publish(shared, settings) do
    captures = Policy.captures(settings)

    events =
      for {event, action} <- Map.get(settings, :aliases, %{}),
          do: {{:event, shared.settings, event}, action, captures[action]}

    # ETS copies this value into the calling process on every scoped event.
    trimmed = %{
      shared
      | ingress: Map.take(shared.ingress, [:slots, :capacity, :ticket, :origin_native]),
        limits:
          Map.take(shared.limits, [
            :event_bytes,
            :history_seconds,
            :account_events_per_second,
            :node_events_per_second
          ])
    }

    :ets.insert(shared.bindings, [{{:settings, shared.settings}, trimmed} | events])
  end

  @doc "Find a recorded account's binding, or create it. Never waits for the writer."
  @spec fetch(:ets.tid(), binary()) :: {:ok, handle()} | {:error, :unbound}
  def fetch(table, account_id), do: fetch(table, account_id, 3)

  defp fetch(_, _, 0), do: {:error, :unbound}

  defp fetch(table, id, attempts) do
    with nil <- lookup(table, id),
         {:ok, key, shared} <- settings(table, id),
         true <- Lease.current?(shared.watch, id) do
      handle = new(shared, id)
      counters = {handle.losses, handle.rate, key}

      # One atomic insert. Losing it means that another process bound the account.
      if :ets.insert_new(table, [{id, handle.ref, counters}, {handle.ref, id, counters}]) do
        send(handle.writer, {:bound, id})
        {:ok, handle}
      else
        fetch(table, id, attempts - 1)
      end
    else
      %{} = handle -> {:ok, handle}
      _ -> {:error, :unbound}
    end
  end

  @doc "Resolve a binding by its account ID or its own reference, without creating one."
  @spec lookup(:ets.tid(), binary() | reference()) :: handle() | nil
  def lookup(table, key) do
    with {_, _, {_, _, settings}} = row <- row(table, key) do
      open(:ets.lookup_element(table, {:settings, settings}, 2), row)
    end
  end

  @doc "The writer's own form of `lookup/2`. It keeps the settings, so nothing is copied twice."
  @spec adopt(:ets.tid(), %{(:all | binary()) => handle()}, binary() | reference()) ::
          handle() | nil
  def adopt(table, shared, key) do
    with {_, _, {_, _, settings}} = row <- row(table, key), do: open(shared[settings], row)
  end

  defp row(table, key) do
    case :ets.lookup(table, key) do
      [{id, ref, counters}] when is_binary(id) -> {id, ref, counters}
      [{ref, id, counters}] -> {id, ref, counters}
      [] -> nil
    end
  end

  defp open(shared, {id, ref, {losses, rate, _}}),
    do: %{shared | account_id: id, ref: ref, losses: losses, rate: rate}

  @doc "The settings a recorded account binds with, and their key, before it has a binding."
  @spec settings(:ets.tid(), binary()) :: {:ok, :all | binary(), handle()} | :error
  def settings(table, id) do
    with [] <- :ets.lookup(table, {:settings, :all}),
         [] <- :ets.lookup(table, {:settings, id}) do
      :error
    else
      [{{_, key}, shared}] -> if Fields.uuid?(id), do: {:ok, key, shared}, else: :error
    end
  end

  @doc "Allocate counters for an account. A reader also uses this for an account without events."
  @spec new(handle(), binary()) :: handle()
  def new(shared, id) do
    now = shared.clock.()
    rate = :atomics.new(2, [])
    RateWindow.touch(rate, @rate, div(now, 1_000_000))

    handle = %{
      shared
      | account_id: id,
        ref: make_ref(),
        losses: :counters.new(@slots, [:atomics]),
        rate: rate
    }

    # No binding was there to charge when the handlers were down.
    if now - :atomics.get(shared.node.outage, 1) < shared.limits.history_seconds * 1_000_000,
      do: drop(handle, :handler_down)

    handle
  end

  @doc """
  Close a binding that no event or loss has used since `cutoff_us` and withdraw it.
  Otherwise return the end of the second in which it was last used.
  """
  @spec evict(handle(), integer()) :: :evicted | {:used, integer()}
  def evict(handle, cutoff_us) do
    case RateWindow.close(handle.rate, @rate, Integer.floor_div(cutoff_us, 1_000_000)) do
      :closed ->
        # The account's row goes first. A producer without it binds again.
        :ets.delete(handle.bindings, handle.account_id)
        :ets.delete(handle.bindings, handle.ref)
        :evicted

      {:used, second} ->
        {:used, (second + 1) * 1_000_000}
    end
  end

  @doc """
  Charge every account for a time without handlers. Accounts bound later within
  one history window are charged when they bind.
  """
  @spec outage(:ets.tid(), node_state(), integer()) :: :ok
  def outage(table, node, now) do
    :atomics.put(node.outage, 1, now)

    for [id] <- :ets.select(table, [{{:"$1", :_, :_}, [{:is_binary, :"$1"}], [[:"$1"]]}]),
        %{} = handle <- [lookup(table, id)],
        do: charge(handle, :handler_down)

    :ok
  end

  @doc "Admit every other root of this account during a probe."
  @spec probe?(handle()) :: boolean()
  def probe?(handle), do: rem(:atomics.add_get(handle.rate, @probe, 1), 2) == 1

  @doc """
  Project and stage one collector event for a handle from `fetch/2` or `lookup/2`.
  The gate charges probe losses to this lease and fences events racing a collector trip.

  Only the terminal of a captured unit's event keeps the operation supplement. An
  invalid or oversized supplement is counted as a loss and the base terminal is
  still staged.
  """
  @spec admit(
          handle(),
          binary(),
          {:collector, map(), integer(), tuple()},
          gate(),
          map() | nil
        ) :: :ok | {:error, atom()}
  def admit(handle, root, event, gate, detail) do
    if Lease.current?(handle.watch, handle.account_id) and Fields.id?(root, "root_"),
      do: reserve(handle, root, event, gate, detail),
      else: {:error, :unbound}
  rescue
    ArgumentError -> {:error, :unbound}
  end

  @doc """
  Account for a missing event on a handle from `fetch/2` or `lookup/2`.
  The collector reports :overload and :sampling once per refused or interrupted
  callback root, so those reasons also count rejected roots. admit/5 counts roots
  that a trip interrupts during admission.
  """
  @spec charge(handle(), atom()) :: :ok | {:error, :unbound | :evicted}
  def charge(handle, reason)
      when reason in [:projection, :context_lost, :handler_down, :overload, :sampling] do
    cond do
      not Lease.current?(handle.watch, handle.account_id) ->
        {:error, :unbound}

      RateWindow.touch(handle.rate, @rate, div(handle.clock.(), 1_000_000)) ->
        drop(handle, reason)
        reject_root(handle, reason)

      true ->
        {:error, :evicted}
    end
  end

  defp reject_root(%{node: node}, :overload),
    do: :counters.add(node.rejected, @rejected_overload, 1)

  defp reject_root(%{node: node}, :sampling),
    do: :counters.add(node.rejected, @rejected_sampling, 1)

  defp reject_root(_, _), do: :ok

  # Losing a start or terminal to a trip ends its callback's frame, so nothing else
  # counts that root. A query keeps the frame, and the root's next event counts it.
  defp interrupt_root(handle, %{payload: %{"phase" => phase}})
       when phase in ["start", "stop", "exception"],
       do: reject_root(handle, :overload)

  defp interrupt_root(_, _), do: :ok

  @doc "The operation to keep for this page event, if its unit is captured."
  @spec captured(handle(), {binary(), binary()}) :: {String.t(), pos_integer()} | nil
  def captured(%{bindings: table, settings: key}, event),
    do: :ets.lookup_element(table, {:event, key, event}, 3, nil)

  @doc "Discard every staged row, charging each account exactly the number removed."
  @spec shed(:ets.tid(), :ets.tid(), node_state()) :: :ok
  def shed(table, slots, node) do
    :atomics.add(node.fence, 1, 1)
    pattern = {:"$1", {:"$2", :_, {:"$3", {:_, :_, :_, :"$4"}, :_}}}

    for {slot, ticket, ref, terminal} <-
          :ets.select(slots, [{pattern, [], [{{:"$1", :"$2", :"$3", :"$4"}}]}]),
        %{} = handle <- [lookup(table, ref)],
        :ets.select_delete(slots, [{{slot, {ticket, :_, :_}}, [], [true]}]) == 1 do
      shed_row(handle, terminal)
    end

    :ok
  end

  defp reserve(handle, root, {:collector, frame, anchor, input}, {mode, active?}, detail) do
    now = handle.clock.()
    before = {total(handle), :atomics.get(handle.node.fence, 1)}

    with true <- allowed?(handle, div(now, 1_000_000), mode),
         {:ok, row, source} <- Draft.project(handle, root, frame, anchor, input),
         detail = supplement(handle, row, source, detail),
         :ok <- enqueue(handle, row, detail, {before, now}, active?) do
      :ok
    else
      false -> refuse(handle, if(mode == :probe, do: :sampling, else: :rate_limit))
      {:error, :overload} = error -> error
      {:error, :sink_backpressure} -> drop(handle, :ingress_busy)
      {:error, reason} when reason in [:oversize, :projection] -> drop(handle, reason)
      _ -> {:error, :unbound}
    end
  end

  defp refuse(handle, reason) do
    if RateWindow.closed?(handle.rate, @rate), do: {:error, :evicted}, else: drop(handle, reason)
  end

  defp supplement(_, _, _, nil), do: {nil, nil}

  defp supplement(
         handle,
         %{payload: %{"phase" => phase} = payload} = row,
         {kind, module, event},
         detail
       )
       when phase in ["stop", "exception"] and kind in ["lv.event", "lv.component_event"] do
    cond do
      is_nil(captured(handle, {module, event})) -> {nil, nil}
      not OperationDetail.valid?(detail, payload["duration_us"]) -> {nil, :projection}
      not fits?(handle, row, OperationDetail.bytes(detail)) -> {nil, :oversize}
      true -> {copy(detail), nil}
    end
  end

  defp supplement(_, _, _, _), do: {nil, nil}

  # A draft reserves the widest row. Do not discard evidence that actually fits.
  defp fits?(handle, row, extra) do
    room = handle.limits.event_bytes - extra

    row.bytes <= room or
      case Draft.materialize(row, handle) do
        {:ok, event} -> event.bytes <= room
        _ -> false
      end
  end

  # A sub-binary would keep its uncharged parent alive while the ring holds it.
  defp copy(detail), do: Map.new(detail, fn {key, value} -> {own(key), own(value)} end)

  defp own(value) when is_binary(value), do: :binary.copy(value)
  defp own(value), do: value

  defp enqueue(handle, row, {detail, loss}, {{total, fence}, now}, active?) do
    cond do
      row.bytes > handle.limits.event_bytes ->
        {:error, :oversize}

      not live?(handle) ->
        {:error, :unbound}

      not active?.() ->
        interrupt_root(handle, row)
        drop(handle, :overload)

      true ->
        # Count before the row is visible, or the writer could seal without the loss.
        if loss, do: drop(handle, loss)
        terminal = if row.payload["phase"] in ["stop", "exception"], do: :atomics.new(1, [])
        insert(handle, row, {handle.ref, {total, fence, detail, terminal}, now}, active?)
    end
  end

  defp live?(handle) do
    Lease.current?(handle.watch) and :ets.member(handle.bindings, handle.ref)
  end

  defp insert(handle, row, credit, active?) do
    with :ok <- Ingress.insert(handle.ingress, row, credit) do
      cond do
        not live?(handle) ->
          invalidate(handle, row, credit)

        not active?.() ->
          rollback(handle, row, credit)

        true ->
          :ok
      end
    end
  end

  defp invalidate(handle, row, credit) do
    if remove(handle, row, credit), do: drop(handle, :context_lost)
    {:error, :unbound}
  end

  defp remove(handle, row, credit) do
    pattern = {:_, {:_, %{payload: %{"event_id" => row.payload["event_id"]}}, credit}}
    :ets.select_delete(handle.ingress.slots, [{pattern, [], [true]}]) == 1
  end

  defp rollback(handle, row, {_, {_, _, _, terminal}, _} = credit) do
    if is_nil(terminal), do: interrupt_root(handle, row), else: mark_terminal(handle, terminal)
    if remove(handle, row, credit), do: shed_row(handle, terminal), else: {:error, :overload}
  end

  # Two independent facts, in either order: the producer observed a trip and
  # the slot owner discarded the terminal. Neither alone implies an interrupted root.
  defp mark_terminal(handle, terminal) do
    if :atomics.add_get(terminal, 1, 1) == 2, do: reject_root(handle, :overload)
  end

  @doc "Charge a staged row removed by the producer or writer racing a trip."
  @spec shed_row(map(), :atomics.atomics_ref() | nil) :: {:error, :overload}
  def shed_row(handle, terminal) do
    unless is_nil(terminal), do: mark_terminal(handle, terminal)
    :counters.add(handle.node.rejected, @rows_shed, 1)
    drop(handle, :overload)
  end

  defp allowed?(handle, second, mode) do
    divisor = if mode == :probe, do: 2, else: 1
    account = div(handle.limits.account_events_per_second, divisor)
    node = div(handle.limits.node_events_per_second, divisor)

    RateWindow.take(handle.rate, @rate, second, account) and
      RateWindow.take(handle.node.rate, 1, second, node)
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

  @doc "Breaker rejections of every binding this writer ever had, including evicted ones."
  @spec rejections(node_state()) :: %{
          rejected_roots: %{overload: non_neg_integer(), sampling: non_neg_integer()},
          staged_rows_shed: non_neg_integer()
        }
  def rejections(%{rejected: counters}) do
    %{
      rejected_roots: %{
        overload: :counters.get(counters, @rejected_overload),
        sampling: :counters.get(counters, @rejected_sampling)
      },
      staged_rows_shed: :counters.get(counters, @rows_shed)
    }
  end

  @doc "Return nonzero reason counts for this tenant since it was bound."
  @spec losses(map()) :: map()
  def losses(handle) do
    for {reason, index} <- @index,
        n = :counters.get(handle.losses, index),
        n > 0,
        into: %{},
        do: {reason, n}
  end
end
