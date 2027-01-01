defmodule GoodBase.Observability.Retention do
  @moduledoc "Prunes expired history in bounded transactions on maintenance nodes."
  use GenServer

  alias GoodBase.Observability.{Capacity, Storage}

  @query [log: false, telemetry_event: nil, timeout: 1_000]
  @limit 1_000
  @cutoff Capacity.cutoff_sql()

  @doc "Starts a local worker. The supervisor selects the retention workload."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    send(self(), :cleanup)
    {:ok, nil}
  end

  @impl true
  def handle_info(:cleanup, state) do
    delay =
      case cleanup() do
        {:ok, @limit} -> 1_000
        {:ok, _} -> 60_000
        {:error, _} -> 10_000
      end

    Process.send_after(self(), :cleanup, delay)
    {:noreply, state}
  end

  @doc "Reads the shared checkpoint even when no retention worker runs locally."
  @spec health() :: map()
  def health do
    case transaction(&checkpoint/1) do
      {:ok, health} ->
        health

      {:error, _} ->
        %{
          status: :unavailable,
          last_cleanup_at: nil,
          pressure: nil,
          minute_rows: nil,
          live_bytes: nil,
          physical_bytes: nil,
          oldest_minute: nil
        }
    end
  end

  defp checkpoint(repo) do
    usage = Capacity.usage(repo)

    # min() reads one index entry. EXISTS can scan the whole table on old statistics.
    sql = """
    SELECT $1::timestamptz IS NULL OR $1 < now() - interval '5 minutes',
           (SELECT min(minute) FROM goodbase_observability.minutes),
           coalesce((SELECT min(minute) FROM goodbase_observability.minutes) < #{@cutoff}, false) OR
           coalesce((SELECT min(inserted_at) FROM goodbase_observability.receipts) < #{@cutoff}, false) OR
           coalesce((SELECT min(end_minute) FROM goodbase_observability.invalidations) <= #{@cutoff}, false)
    """

    [[stale, oldest, behind]] = repo.query!(sql, [usage.last_cleanup_at], @query).rows

    status =
      cond do
        usage.clock_skew -> :clock_skew
        stale -> :stale
        behind -> :behind
        true -> :ok
      end

    {:ok, Map.merge(usage, %{status: status, oldest_minute: oldest})}
  end

  @doc "Deletes at most 1,000 expired records, returning the combined delete count."
  @spec cleanup() :: {:ok, non_neg_integer()} | {:error, atom()}
  def cleanup do
    transaction(fn repo ->
      with :ok <- Storage.try_lock(repo),
           false <- Capacity.usage(repo).clock_skew do
        prune(repo)
      else
        true -> {:error, :clock_skew}
        error -> error
      end
    end)
  end

  defp transaction(fun) do
    Storage.write_transaction(fun)
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @orphan """
  updated_at < #{@cutoff}
  AND NOT EXISTS (SELECT FROM goodbase_observability.minutes m
                  WHERE m.epoch = c.epoch AND m.collector_id = c.collector_id)
  AND NOT EXISTS (SELECT FROM goodbase_observability.invalidations i
                  WHERE i.epoch = c.epoch AND i.collector_id = c.collector_id)
  """

  defp prune(repo) do
    minutes = delete(repo, "minutes", "minute", "minute < #{@cutoff}", @limit)

    # Receipts outlive the minute they protect: admission rejects future minutes.
    others = [
      {"invalidations", "end_minute", "end_minute <= #{@cutoff}"},
      {"receipts", "inserted_at", "inserted_at < #{@cutoff}"},
      {"collectors", "updated_at", @orphan}
    ]

    total =
      Enum.reduce(others, minutes, fn {table, age, condition}, count ->
        count + delete(repo, table, age, condition, @limit - count)
      end)

    sql = """
    UPDATE goodbase_observability.capacity
    SET minute_rows = minute_rows - $1, last_cleanup_at = now() WHERE singleton
    """

    %{num_rows: 1} = repo.query!(sql, [minutes], @query)
    {:ok, total}
  end

  defp delete(_, _, _, _, 0), do: 0

  # Ordering by the indexed age column keeps the plan on its index. Without it,
  # statistics from before a large drain choose a sequential scan of the table.
  defp delete(repo, table, age, condition, limit) do
    sql = """
    WITH expired AS MATERIALIZED (
      SELECT c.ctid FROM goodbase_observability.#{table} c WHERE #{condition}
      ORDER BY c.#{age} LIMIT $1
    )
    DELETE FROM goodbase_observability.#{table} t USING expired WHERE t.ctid = expired.ctid
    """

    repo.query!(sql, [limit], @query).num_rows
  end
end
