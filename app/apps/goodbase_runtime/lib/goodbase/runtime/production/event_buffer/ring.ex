defmodule GoodBase.Runtime.Production.EventBuffer.Ring do
  @moduledoc """
  One account's FIFO and root index. The node writer owns all partitions and
  checks the net cost of tenant eviction before applying any mutation.
  Sequence numbers are root-relative and never renumber after eviction.

  A root may hold one private operation supplement, charged to the ring with
  its terminal row. Byte pressure sheds supplements, oldest first, before any
  row is evicted or rejected. Supplements never leave through events/2.
  """

  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Observation.Event
  alias GoodBase.Runtime.Production.EventBuffer.Admission
  alias GoodBase.Runtime.Production.OperationDetail

  @doc "Create an empty tenant history with an independent sequence and seal watermark."
  def new(handle) do
    %{
      handle: handle,
      rows: :queue.new(),
      details: :queue.new(),
      roots: %{},
      count: 0,
      bytes: 0,
      watermark: 0,
      next_seal: nil,
      ids: MapSet.new()
    }
  end

  @doc "Commit an eligible row under tenant and node limits, retaining the old ring on rejection."
  def append(ring, {row, detail}, before, state, now) do
    root = row.payload["root_id"]
    limits = ring.handle.limits

    with :ok <- unique(ring, row.payload["event_id"]),
         {:ok, cut} <- select(ring.roots[root], row.payload, before, state, now),
         {:ok, event} <- Event.commit(row, ring.handle.epoch, cut.rank + 1),
         true <- event.bytes <= limits.account_bytes,
         room = min(limits.account_bytes, limits.node_bytes - state.bytes + ring.bytes),
         {next, shed} =
           ring |> insert(root, cut, event, now) |> attach(root, detail) |> trim(limits, room),
         true <- fits?(state, ring, next, limits) do
      evictions = ring.count + 1 - next.count
      Admission.removed(ring.handle, :eviction, evictions)
      Enum.each(shed, &shed_loss(ring.handle, &1 == root and detail != nil))
      next
    else
      {:error, reason} -> reject(ring, reason)
      false -> reject(ring, :capacity)
    end
  end

  defp shed_loss(handle, true), do: Admission.drop(handle, :capacity)
  defp shed_loss(handle, false), do: Admission.removed(handle, :eviction, 1)

  defp unique(ring, id) do
    if MapSet.member?(ring.ids, id), do: {:error, :duplicate}, else: :ok
  end

  defp reject(ring, reason) do
    Admission.drop(ring.handle, reason)
    ring
  end

  defp fits?(state, ring, next, limits) do
    state.bytes + next.bytes - ring.bytes <= limits.node_bytes and
      state.count + next.count - ring.count <= limits.node_events and
      state.roots + map_size(next.roots) - map_size(ring.roots) <= limits.node_roots
  end

  defp select(nil, %{"phase" => "start", "evidence" => "root"} = event, before, state, _now) do
    "ep_" <> suffix = state.ingress.epoch

    {:ok,
     %{
       id: Context.id("obs_" <> suffix <> "_"),
       root: event["root_id"],
       start_id: event["event_id"],
       span: event["span_id"],
       emitter: event["emitter_id"],
       action: event["attrs"]["event"],
       kind: event["kind"],
       at: event["at"],
       start_us: event["mono_us"],
       public_emitter: Context.id("em_"),
       terminal: nil,
       detail: nil,
       deadline: nil,
       rank: 0,
       removed: 0,
       before: before,
       losses: nil,
       revision: nil
     }}
  end

  defp select(nil, _, _, _, _), do: {:error, :unconfirmed}

  defp select(%{deadline: deadline}, _, _, _, now) when is_integer(deadline) and now >= deadline,
    do: {:error, :late}

  defp select(
         %{span: span, emitter: emitter, start_us: start} = cut,
         %{
           "parent_span_id" => span,
           "emitter_id" => emitter,
           "kind" => "db.query",
           "mono_us" => time
         },
         _,
         _,
         _
       )
       when time >= start, do: {:ok, cut}

  defp select(
         %{
           span: span,
           emitter: emitter,
           kind: kind,
           terminal: nil,
           action: action,
           start_us: start
         } = cut,
         %{
           "kind" => kind,
           "span_id" => span,
           "emitter_id" => emitter,
           "phase" => phase,
           "attrs" => %{"event" => action},
           "mono_us" => time
         } = event,
         _,
         state,
         now
       )
       when phase in ["stop", "exception"] and time >= start do
    terminal = %{
      event_id: event["event_id"],
      phase: phase,
      duration_us: event["duration_us"],
      at: event["at"],
      mono_us: time
    }

    {:ok, %{cut | terminal: terminal, deadline: now + state.grace}}
  end

  defp select(_, _, _, _, _), do: {:error, :unconfirmed}

  defp insert(ring, root, cut, event, now) do
    cut =
      Map.merge(cut, %{
        rank: cut.rank + 1,
        expires: now + ring.handle.limits.history_seconds * 1_000_000
      })

    %{
      ring
      | rows: :queue.in({now, event}, ring.rows),
        next_seal: min(ring.next_seal, cut.deadline),
        ids: MapSet.put(ring.ids, event.payload["event_id"]),
        count: ring.count + 1,
        bytes: ring.bytes + event.bytes,
        roots: Map.put(ring.roots, root, cut)
    }
  end

  defp attach(ring, _, nil), do: ring

  defp attach(ring, root, detail) do
    %{
      ring
      | details: :queue.in(root, ring.details),
        bytes: ring.bytes + OperationDetail.bytes(detail),
        roots: Map.update!(ring.roots, root, &%{&1 | detail: detail})
    }
  end

  defp trim(ring, limits, room, shed \\ []) do
    cond do
      ring.count > limits.account_events ->
        trim(remove(ring), limits, room, shed)

      ring.bytes > room and not :queue.is_empty(ring.details) ->
        {root, ring} = detach(ring)
        trim(ring, limits, room, [root | shed])

      ring.bytes > limits.account_bytes ->
        trim(remove(ring), limits, room, shed)

      true ->
        {ring, shed}
    end
  end

  defp detach(ring) do
    {{:value, root}, details} = :queue.out(ring.details)
    cut = Map.fetch!(ring.roots, root)
    roots = Map.put(ring.roots, root, %{cut | detail: nil, revision: revise(cut)})

    {root,
     %{
       ring
       | details: details,
         bytes: ring.bytes - OperationDetail.bytes(cut.detail),
         roots: roots
     }}
  end

  defp revise(cut), do: if(cut.revision, do: Context.id("rev_"))

  defp remove(ring) do
    {{:value, {_, event}}, rows} = :queue.out(ring.rows)
    root = event.payload["root_id"]
    ring = release(ring, ring.roots[root], event.payload["event_id"])
    cut = Map.fetch!(ring.roots, root)

    roots =
      if cut.removed + 1 == cut.rank do
        Map.delete(ring.roots, root)
      else
        Map.put(ring.roots, root, %{cut | removed: cut.removed + 1, revision: revise(cut)})
      end

    %{
      ring
      | rows: rows,
        ids: MapSet.delete(ring.ids, event.payload["event_id"]),
        count: ring.count - 1,
        bytes: ring.bytes - event.bytes,
        roots: roots
    }
  end

  # Terminals and details are queued in the same order, so an evicted terminal owns the head.
  defp release(ring, %{detail: %{}, terminal: %{event_id: id}}, id),
    do: ring |> detach() |> elem(1)

  defp release(ring, _, _), do: ring

  @doc "When `sweep/2` next has something to do, or nil while this history is empty."
  def due(ring) do
    # Atoms sort after numbers, so an absent time never wins.
    case :queue.peek(ring.rows) do
      {:value, {time, _}} ->
        min(ring.next_seal, time + ring.handle.limits.history_seconds * 1_000_000)

      :empty ->
        ring.next_seal
    end
  end

  @doc "Expire retained events and seal any terminal roots whose grace periods have elapsed."
  def sweep(ring, now) do
    next = expire(ring, now - ring.handle.limits.history_seconds * 1_000_000)
    Admission.removed(ring.handle, :expired, ring.count - next.count)

    if next.next_seal <= now do
      Enum.reduce(next.roots, %{next | next_seal: nil}, fn {_, cut}, acc ->
        advance(acc, cut, now)
      end)
    else
      next
    end
  end

  defp advance(ring, %{revision: nil, deadline: deadline} = cut, now) when is_integer(deadline) do
    if deadline <= now do
      watermark = ring.watermark + 1
      sealed = Map.put(seal(cut, ring.handle), :watermark, watermark)
      %{ring | roots: Map.put(ring.roots, cut.root, sealed), watermark: watermark}
    else
      %{ring | next_seal: min(deadline, ring.next_seal)}
    end
  end

  defp advance(ring, _, _), do: ring

  defp expire(ring, cutoff) do
    case :queue.peek(ring.rows) do
      {:value, {time, _}} when time <= cutoff -> expire(remove(ring), cutoff)
      _ -> ring
    end
  end

  defp seal(cut, handle) do
    pending =
      :ets.select_count(
        handle.ingress.slots,
        [{{:_, {:_, :_, {handle.ref, :_, :_}}}, [], [true]}]
      )

    losses = %{dropped: Admission.total(handle) - cut.before, pending: pending}
    %{cut | revision: Context.id("rev_"), losses: losses}
  end

  @doc "Return public events for one root with emitter identity and ordering scoped to that observation."
  def events(ring, cut) do
    events =
      for {_, event} <- :queue.to_list(ring.rows), event.payload["root_id"] == cut.root do
        {:ok, data} = Event.public(event)
        data
      end

    ranks =
      events
      |> Enum.sort_by(&String.to_integer(&1["emitter_seq"]))
      |> Enum.with_index(1)
      |> Map.new(fn {data, rank} -> {data["event_id"], Integer.to_string(rank)} end)

    for data <- events do
      %{data | "emitter_seq" => ranks[data["event_id"]], "emitter_id" => cut.public_emitter}
    end
  end
end
