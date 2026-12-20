defmodule GoodBase.Runtime.Observation.Store.History do
  @moduledoc """
  Private to the writer. Numeric keys are consecutive even across a full
  eviction. The single metadata row outlives all event rows.
  """

  alias GoodBase.Runtime.Observation.Event

  @doc """
  Creates private history for the writer with count, byte and age limits.
  Age is measured in microseconds from commit.
  """
  def new(epoch, count, bytes, age)
      when count in 1..10_000 and bytes in 1..8_388_608 and age in 1..300_000_000 do
    :ets.new(__MODULE__, [:private, :named_table, :ordered_set])

    save(%{
      epoch: epoch,
      max_count: count,
      max_bytes: bytes,
      max_age: age,
      bytes: 0,
      latest_seq: 0,
      evicted_through: 0,
      evicted_us: nil
    })
  end

  defp meta, do: :ets.lookup_element(__MODULE__, :meta, 2)
  defp save(meta), do: :ets.insert(__MODULE__, {:meta, meta})

  @doc """
  Assigns the next sequence, applies retention limits and returns the committed event.
  An event can be evicted immediately if it exceeds the history budget.
  """
  def append(row, now) do
    meta = meta()
    seq = meta.latest_seq + 1

    with {:ok, event} <- Event.commit(row, meta.epoch, seq) do
      :ets.insert(__MODULE__, {seq, now, event})
      prune(%{meta | latest_seq: seq, bytes: meta.bytes + event.bytes}, now)
      {:ok, event}
    else
      {:error, :invalid_sequence} -> {:error, :fenced}
      error -> error
    end
  end

  @doc "Evicts oldest rows until all retention limits hold at the supplied monotonic time."
  def sweep(now), do: prune(meta(), now)

  defp prune(%{evicted_through: last, latest_seq: last} = meta, _), do: save(meta)

  defp prune(meta, now) do
    first = meta.evicted_through + 1
    time = time(first)

    if meta.latest_seq - meta.evicted_through > meta.max_count or
         meta.bytes > meta.max_bytes or time + meta.max_age <= now do
      [{_, _, row}] = :ets.take(__MODULE__, first)

      prune(
        %{meta | evicted_through: first, evicted_us: time, bytes: meta.bytes - row.bytes},
        now
      )
    else
      save(meta)
    end
  end

  defp time(seq), do: :ets.lookup_element(__MODULE__, seq, 2)

  @doc "Returns the epoch, sequence and eviction bounds, retained bytes and oldest commit time."
  def bounds do
    meta = meta()
    first = meta.evicted_through + 1

    %{
      epoch: meta.epoch,
      latest_seq: meta.latest_seq,
      evicted_through: meta.evicted_through,
      oldest_us: if(first <= meta.latest_seq, do: time(first)),
      bytes: meta.bytes
    }
  end

  @doc """
  Finds the last sequence committed strictly before the deadline, or zero if none.
  Returns `{:error, :checkpoint_lost}` if eviction obscures the boundary.
  """
  def before(deadline) do
    meta = meta()

    cond do
      deadline == 0 -> {:ok, 0}
      meta.evicted_us != nil and meta.evicted_us >= deadline -> {:error, :checkpoint_lost}
      true -> {:ok, search(meta.evicted_through, meta.latest_seq, deadline)}
    end
  end

  defp search(lo, lo, _), do: lo

  defp search(lo, hi, deadline) do
    mid = div(lo + hi + 1, 2)
    if time(mid) < deadline, do: search(mid, hi, deadline), else: search(lo, mid - 1, deadline)
  end

  @doc """
  Reads up to the query limit after `after_seq` through `through_seq` inclusive.
  The caller must filter the returned rows by visibility.
  """
  def scan(query) do
    meta = meta()
    through = min(query.through_seq, meta.latest_seq)
    start = max(query.after_seq, meta.evicted_through)
    last = min(start + query.limit, through)
    rows = for seq <- (start + 1)..last//1, do: :ets.lookup_element(__MODULE__, seq, 3)

    %{
      rows: rows,
      examined_through: max(query.after_seq, last),
      evicted_through: meta.evicted_through
    }
  end

  @doc "Drops rows evicted since the scan and updates the batch's eviction boundary."
  def recheck(batch, query) do
    evicted = meta().evicted_through
    start = max(query.after_seq, batch.evicted_through)
    removed = max(0, evicted - start)
    %{batch | evicted_through: evicted, rows: Enum.drop(batch.rows, removed)}
  end
end
