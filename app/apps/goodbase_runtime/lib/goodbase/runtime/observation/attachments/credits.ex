defmodule GoodBase.Runtime.Observation.Attachments.Credits do
  @moduledoc false

  alias GoodBase.Runtime.Observation.{Event, Store}

  @reserved 0
  @admitted -1
  @writing -2
  @rejected -3

  @doc "Creates the protected credit table in the process that manages trace attachments."
  def new do
    :ets.new(__MODULE__, [:named_table, :protected])
  end

  defp key(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term))

  @doc "Prevents the writer from accepting further points for the observation."
  def block(id), do: :ets.insert(__MODULE__, {key(id), :blocked})

  @doc "Requires emission before close and a writer claim before seal."
  def close(id, close, seal), do: :ets.insert(__MODULE__, {key(id), {close, seal}})

  @doc "Clears a write restriction by observation ID or removes a credit by reference."
  def release(id), do: :ets.delete(__MODULE__, key(id))

  @doc """
  Reserves a credit and stages one point within the 256 KiB trace budget.
  Use the returned entry with `result/2` to check for a commit.
  """
  def stage(handle, run, point, deadline) do
    with {:ok, row} <- project(run, point),
         true <- run.bytes + row.bytes <= 256 * 1024 do
      ref = make_ref()
      status = :atomics.new(1, [])

      fence = %{
        id: key(run.lease.observation_id),
        owner: run.owner,
        deadline: deadline,
        prefix: run.prefix,
        writer: :ets.info(handle.slots, :owner)
      }

      :ets.insert(__MODULE__, {key(ref), key(row), status, fence})

      case Store.stage_trace(handle, row, ref) do
        :ok ->
          entry = %{
            ref: ref,
            status: status,
            point: point,
            bytes: row.bytes,
            event_id: row.payload["event_id"],
            span_id: row.payload["span_id"]
          }

          {:ok, entry}

        error ->
          release(ref)
          error
      end
    else
      false -> {:error, :sink_backpressure}
      {:error, _} -> {:error, :fenced}
    end
  end

  @doc "Lets the table owner admit the exact row reserved for this credit once."
  def admit(ref, row) do
    with [{_, digest, status, _}] <- :ets.lookup(__MODULE__, key(ref)),
         true <- digest == key(row),
         true <- self() == :ets.info(__MODULE__, :owner),
         :ok <- :atomics.compare_exchange(status, 1, @reserved, @admitted) do
      :ok
    else
      _ -> {:error, :fenced}
    end
  end

  @doc """
  Lets the designated writer claim the next point in sequence if the owner is alive
  and the credit deadline and observation cutoffs allow the write.
  """
  def fence(ref, row, now) do
    with [{_, digest, status, fence}] <- :ets.lookup(__MODULE__, key(ref)),
         true <- digest == key(row),
         true <- self() == fence.writer,
         true <- now < fence.deadline and Process.alive?(fence.owner),
         true <- allowed?(fence.id, row.payload["mono_us"], now),
         true <- :atomics.get(fence.prefix, 1) + 1 == row.payload["attrs"]["trace_seq"],
         :ok <- :atomics.compare_exchange(status, 1, @admitted, @writing) do
      :ok
    else
      _ -> {:error, :fenced}
    end
  end

  defp allowed?(id, time, now) do
    case :ets.lookup(__MODULE__, id) do
      [] -> true
      [{_, :blocked}] -> false
      [{_, {close, seal}}] -> time < close and now < seal
    end
  end

  @doc "Publishes the writer's commit sequence or rejection before notifying the table owner."
  def acknowledge(ref, result) do
    case :ets.lookup(__MODULE__, key(ref)) do
      [{_, _, status, %{writer: writer} = fence}] when writer == self() ->
        publish(status, fence, result)
        send(:ets.info(__MODULE__, :owner), :reconcile)

      _ ->
        :ok
    end

    :ok
  end

  defp publish(status, fence, {:ok, ack}) do
    :atomics.put(fence.prefix, 1, ack.trace_seq)
    :atomics.put(status, 1, String.to_integer(ack.seq))
  end

  defp publish(status, _, _) do
    :atomics.put(status, 1, @rejected)
  end

  @doc """
  Returns the commit acknowledgment, `:pending` or `:rejected`.
  Cancellation can reject an admitted point only before the writer claims it.
  """
  def result(entry, cancel?) do
    if cancel?, do: :atomics.compare_exchange(entry.status, 1, @admitted, @rejected)

    case :atomics.get(entry.status, 1) do
      @rejected ->
        :rejected

      seq when seq > 0 ->
        {:ok,
         %{
           seq: Integer.to_string(seq),
           trace_seq: entry.point.trace_seq,
           event_id: entry.event_id,
           span_id: entry.span_id
         }}

      _ ->
        :pending
    end
  end

  @doc "Appends 128 random bits encoded as lowercase hex to the supplied prefix."
  def id(prefix), do: prefix <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  defp project(run, point) do
    lease = run.lease

    attrs = %{
      "trace_id" => lease.trace_id,
      "process_id" => run.process_id,
      "trace_seq" => point.trace_seq,
      "definition_id" => point.definition_id,
      "mfa" => run.definitions[point.definition_id]
    }

    data = %{
      "kind" => "beam.call",
      "phase" => "point",
      "evidence" => "unlinked",
      "span_id" => id("sp_"),
      "event_id" => id("ev_"),
      "emitter_id" => run.emitter,
      "emitter_seq" => Integer.to_string(point.trace_seq),
      "attrs" => attrs,
      "mono_us" => point.mono_us,
      "at" => DateTime.to_iso8601(DateTime.add(lease.anchor_utc, point.mono_us, :microsecond))
    }

    payload = if run.view_id, do: Map.put(data, "view_id", run.view_id), else: data
    Event.trace(lease.epoch, payload, Map.take(run, [:trace_id, :process_id, :definitions]))
  end
end
