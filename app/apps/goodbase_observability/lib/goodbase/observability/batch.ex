defmodule GoodBase.Observability.Batch do
  @moduledoc "One immutable collector checkout, retried under the same receipt until acknowledged."

  alias GoodBase.Observability.{Capacity, Storage}

  @query [log: false, telemetry_event: nil, timeout: 1_000]
  # 32 operations with eight outcomes, 32 gaps, and every name, label and
  # counter at its maximum make a batch of 250,757 bytes.
  @max_bytes 262_144
  @insert [prefix: "goodbase_observability"] ++ @query

  @doc "Freezes deployment identity alongside the sealed counters, before the first attempt."
  @spec new(map(), list()) :: map()
  def new(snapshot, gaps) do
    Map.merge(snapshot, %{
      gaps: gaps,
      batch_id: Ecto.UUID.generate(),
      node_id: label("OBSERVABILITY_NODE_ID", 255),
      rollout_id: label("OBSERVABILITY_ROLLOUT_ID", 128),
      boot_id: boot_id()
    })
  end

  defp label(key, limit) do
    value = System.get_env(key, "unknown")
    if byte_size(value) in 1..limit and String.valid?(value), do: value, else: "unknown"
  end

  defp boot_id do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        id = Ecto.UUID.generate()
        :persistent_term.put(__MODULE__, id)
        id

      id ->
        id
    end
  end

  @doc "Commits a receipt, registration, counters and loss ranges in one fenced transaction."
  @spec persist(map()) :: :ok | {:error, atom()}
  def persist(batch) do
    if :erlang.external_size(batch) > @max_bytes do
      {:error, :conflict}
    else
      digest = :crypto.hash(:sha256, :erlang.term_to_binary(batch, [:deterministic]))

      case Storage.write_transaction(&write(&1, batch, digest)) do
        {:ok, result} -> result
        error -> error
      end
    end
  rescue
    e in Postgrex.Error ->
      if e.postgres[:code] in [:unique_violation, :check_violation, :numeric_value_out_of_range],
        do: {:error, :conflict},
        else: {:error, :unavailable}

    _ ->
      {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp write(repo, batch, digest) do
    sql = """
    SELECT s.epoch, r.digest, $2::timestamptz < #{Capacity.cutoff_sql()}
    FROM goodbase_observability.storage_info s
    LEFT JOIN goodbase_observability.receipts r ON r.epoch=s.epoch AND r.batch_id=$1
    """

    id = Ecto.UUID.dump!(batch.batch_id)

    with :ok <- Storage.try_lock(repo) do
      case repo.query!(sql, [id, batch.minute], @query).rows do
        [[_, _, true]] ->
          {:error, :expired}

        [[_, ^digest, false]] ->
          {:ok, :ok}

        [[epoch, nil, false]] ->
          insert(repo, batch, %{epoch: epoch, batch_id: id, digest: digest})

        _ ->
          {:error, :conflict}
      end
    end
  end

  defp insert(repo, batch, receipt) do
    key = %{epoch: receipt.epoch, collector_id: Ecto.UUID.dump!(batch.collector_id)}

    case overlap(repo, key, batch) do
      nil -> insert_measurements(repo, key, batch, receipt)
      other -> reject_overlap(repo, key, batch, other)
    end
  end

  defp reject_overlap(repo, key, batch, other) do
    interval = {batch.minute, DateTime.add(batch.minute, 60)}

    with :ok <- record_losses(repo, key, batch, [interval | batch.gaps]) do
      invalidate(repo, %{key | collector_id: other}, [interval])
      {:ok, {:error, :duplicate_collector}}
    end
  end

  defp insert_measurements(repo, key, batch, receipt) do
    rows = measurements(batch, Map.put(key, :minute, batch.minute))

    with :ok <- reserve(repo, batch, length(rows)),
         :ok <- register(repo, key, batch) do
      invalidate(repo, key, batch.gaps)
      repo.insert_all("minutes", rows, @insert)
      repo.insert_all("receipts", [receipt], @insert)
      {:ok, :ok}
    else
      {:error, :capacity} when rows != [] and batch.gaps != [] ->
        # Commit the idempotent losses but leave the measurement receipt unclaimed.
        with :ok <- record_losses(repo, key, batch, batch.gaps), do: {:ok, {:error, :capacity}}

      error ->
        error
    end
  end

  defp reserve(repo, %{shutdown: true, coverage: :partial, minute: minute}, count),
    do: Capacity.reserve(repo, minute, count, :shutdown)

  defp reserve(repo, batch, count), do: Capacity.reserve(repo, batch.minute, count)

  defp record_losses(repo, key, batch, gaps) do
    with :ok <- Capacity.reserve(repo, batch.minute, 0),
         :ok <- register(repo, key, batch) do
      invalidate(repo, key, gaps)
      :ok
    end
  end

  defp measurements(%{gaps_only: true}, _), do: []

  # One heartbeat per observed operation, even when idle, so an idle minute
  # differs from one that was not recorded.
  defp measurements(batch, key) do
    heartbeats =
      for {name, revision} <- batch.operations do
        %{
          metric: "heartbeat",
          subject: name,
          outcome: "unknown",
          revision: revision,
          layout: 1,
          partial: batch.coverage != :complete
        }
      end

    Enum.map(heartbeats ++ batch.rows, &Map.merge(&1, key))
  end

  defp overlap(_, _, %{gaps_only: true}), do: nil
  defp overlap(_, _, %{node_id: "unknown"}), do: nil

  defp overlap(repo, key, batch) do
    sql = """
    SELECT collector_id FROM goodbase_observability.minutes
    JOIN goodbase_observability.collectors USING (epoch, collector_id)
    WHERE epoch=$1 AND minute=$2 AND metric='heartbeat' AND node_id=$3 AND collector_id<>$4 LIMIT 1
    """

    case repo.query!(sql, [key.epoch, batch.minute, batch.node_id, key.collector_id], @query).rows do
      [] -> nil
      [[id]] -> id
    end
  end

  defp register(repo, key, batch) do
    sql = """
    INSERT INTO goodbase_observability.collectors AS c
      (epoch,collector_id,node_id,boot_id,build_id,rollout_id) VALUES ($1,$2,$3,$4,$5,$6)
    ON CONFLICT (epoch, collector_id) DO UPDATE SET updated_at=now()
    WHERE (c.node_id,c.boot_id,c.build_id,c.rollout_id) = ($3,$4,$5,$6)
    """

    args = [
      key.epoch,
      key.collector_id,
      batch.node_id,
      Ecto.UUID.dump!(batch.boot_id),
      batch.build_id,
      batch.rollout_id
    ]

    case repo.query!(sql, args, @query).num_rows do
      1 -> :ok
      0 -> {:error, :duplicate_collector}
    end
  end

  defp invalidate(repo, key, gaps) do
    rows = for {first, last} <- gaps, do: Map.merge(key, %{start_minute: first, end_minute: last})
    repo.insert_all("invalidations", rows, [on_conflict: :nothing] ++ @insert)
  end
end
