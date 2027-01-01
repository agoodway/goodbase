defmodule GoodBase.Observability.Capacity do
  @moduledoc "Transactional admission for closed UTC minutes and loss-only batches."

  alias GoodBase.Observability

  @query [log: false, telemetry_event: nil, timeout: 1_000]
  @max_rows 5_000_000
  # The accounting triggers charge 2,048 live bytes per minute row and 512 per
  # receipt. On PostgreSQL 17 a minute row measured 922 to 1,842 physical bytes,
  # counting indexes, TOAST, up to one receipt, 80-byte subjects and the dead
  # rows retention leaves between default autovacuum runs. So 2,048 per row
  # bounds both budgets, and max_rows stops writes first unless a byte limit is
  # set explicitly.
  @minute_bytes 2_048
  @receipt_bytes 512
  # Collectors, invalidations, empty relations and the write margins below.
  @floor_bytes 16 * 1_024 * 1_024
  # One registration and 32 gaps, plus a receipt or two overlap invalidations.
  @support_bytes 2_048 + 34 * 512
  @cutoff "date_trunc('minute', now(), 'UTC') - interval '168 hours'"
  @usage """
  SELECT now(), date_trunc('minute', now(), 'UTC'), #{@cutoff}, last_cleanup_at,
         minute_rows, live_bytes,
         (SELECT sum(pg_total_relation_size(oid))::bigint FROM pg_class
          WHERE relnamespace = 'goodbase_observability'::regnamespace AND relkind IN ('r','m'))
  FROM goodbase_observability.capacity WHERE singleton
  """

  @doc "SQL expression for the first retained UTC minute at transaction start."
  @spec cutoff_sql() :: String.t()
  def cutoff_sql, do: @cutoff

  @doc "Reads the database clock and capacity counters, including index and TOAST storage."
  @spec usage(module()) :: map()
  def usage(repo) do
    [[now, current, cutoff, last, rows, live, physical]] = repo.query!(@usage, [], @query).rows
    opts = Application.get_env(:goodbase_observability, Observability, [])
    max_rows = Keyword.get(opts, :max_rows, @max_rows)

    usage = %{
      current_minute: current,
      cutoff: cutoff,
      last_cleanup_at: last,
      clock_skew: skew?(now, last),
      minute_rows: rows,
      live_bytes: live,
      physical_bytes: physical,
      max_rows: max_rows,
      max_bytes:
        Keyword.get_lazy(opts, :max_bytes, fn ->
          budget(max_rows, @minute_bytes + @receipt_bytes)
        end),
      max_physical_bytes:
        Keyword.get_lazy(opts, :max_physical_bytes, fn -> budget(max_rows, @minute_bytes) end)
    }

    true =
      is_integer(usage.max_rows) and is_integer(usage.max_bytes) and
        is_integer(usage.max_physical_bytes)

    Map.put(usage, :pressure, full?(usage, 1))
  end

  # Rounds up so a full max_rows still fits below the 95% writers may use.
  defp budget(rows, row_bytes) when is_integer(rows),
    do: div((rows * row_bytes + @floor_bytes) * 100 + 94, 95)

  # Pin the VM's wall-to-monotonic offset so a jump affecting both PostgreSQL
  # and the app cannot advance the deletion horizon unnoticed on a shared host.
  defp skew?(now, last) do
    offset = System.time_offset(:millisecond)
    key = {__MODULE__, :clock_offset}
    if is_nil(:persistent_term.get(key, nil)), do: :persistent_term.put(key, offset)

    abs(offset - :persistent_term.get(key)) > 5_000 or
      abs(DateTime.diff(now, DateTime.utc_now(), :millisecond)) > 5_000 or
      (not is_nil(last) and DateTime.after?(last, now))
  end

  # Keep the final 5% of both budgets for diagnostics. Even those must fit
  # below the emergency ceiling with room for heap and index page splits.
  defp full?(usage, count) do
    percent = if count == 0, do: 100, else: 95
    bytes = count * @minute_bytes

    (count > 0 and usage.minute_rows + count > usage.max_rows) or
      usage.live_bytes + bytes + @support_bytes > div(usage.max_bytes * percent, 100) or
      usage.physical_bytes + bytes + 262_144 > div(usage.max_physical_bytes * percent, 100)
  end

  @type result :: :ok | {:error, :expired | :capacity | :unavailable | :clock_skew}

  @doc "Reserves minute rows under the writer lock. Roll back on any subsequent write failure."
  @spec reserve(module(), DateTime.t(), non_neg_integer()) :: result()
  def reserve(repo, minute, count), do: reserve(repo, minute, count, :closed)

  @doc "A partial shutdown measurement may cover the current database minute."
  @spec reserve(module(), DateTime.t(), non_neg_integer(), :closed | :shutdown) :: result()
  def reserve(repo, minute, count, mode)
      when is_integer(count) and count >= 0 and mode in [:closed, :shutdown] do
    true = repo.in_transaction?()
    usage = usage(repo)

    cond do
      usage.clock_skew -> {:error, :clock_skew}
      not permitted?(minute, usage.current_minute, count, mode) -> {:error, :clock_skew}
      DateTime.before?(minute, usage.cutoff) -> {:error, :expired}
      full?(usage, count) -> {:error, :capacity}
      count == 0 -> :ok
      true -> increment(repo, count)
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp permitted?(minute, current, count, mode) do
    case DateTime.compare(minute, current) do
      :lt -> true
      :eq -> count == 0 or mode == :shutdown
      :gt -> false
    end
  end

  defp increment(repo, count) do
    sql =
      "UPDATE goodbase_observability.capacity SET minute_rows = minute_rows + $1 WHERE singleton"

    case repo.query(sql, [count], @query) do
      {:ok, %{num_rows: 1}} -> :ok
      _ -> {:error, :unavailable}
    end
  end
end
