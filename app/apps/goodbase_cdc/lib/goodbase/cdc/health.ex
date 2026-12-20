defmodule GoodBase.CDC.Health do
  @moduledoc false
  import GoodBase.CDC
  alias GoodBase.CDC.Manifest
  require Logger

  @doc "Emits queue and slot measurements and tracks continuous backlog and inactivity."
  def sample(opts, previous) do
    state = slot(opts, previous)
    if Keyword.get(opts, :reader, true), do: check_source(opts)
    measure(fn -> destinations(opts) end)
    measure(fn -> disk(opts) end)
    state
  end

  defp check_source(opts) do
    Manifest.verify!(opts)
  rescue
    _ ->
      signal(:reader_unavailable, %{count: 1})
      Logger.error("CDC source registration or catalog mismatch")
  end

  defp measure(fun) do
    fun.()
  rescue
    _ -> Logger.error("CDC health measurement failed")
  end

  defp destinations(opts) do
    for [id, pending, age, retries, failed, review] <-
          query(
            """
            SELECT destination,count(*) FILTER(WHERE state='pending'),
              coalesce(extract(epoch from now()-(min(created_at) FILTER(WHERE state='pending')))::bigint,0),sum(attempts)::bigint,
              count(*) FILTER(WHERE state='quarantined'),
              count(*) FILTER(WHERE state='quarantined' AND created_at<now()-$1::int*interval '1 day')
            FROM cdc_work WHERE finished_at IS NULL GROUP BY destination
            """,
            [Keyword.get(opts, :review_days, 30)]
          ).rows do
      signal(
        :destination,
        %{pending: pending, age: age, retries: retries, failed: failed, review: review},
        %{destination: id}
      )

      alert(:pending, age, opts, {60, 900})
      if review > 0, do: Logger.error("CDC quarantine review overdue")
    end
  end

  defp slot(opts, previous) do
    [[active, status, lag, retained, budget, last]] =
      query(
        """
        SELECT coalesce(active,false),coalesce(wal_status,'missing'),pg_wal_lsn_diff(pg_current_wal_lsn(),confirmed_flush_lsn)::bigint,
          pg_wal_lsn_diff(pg_current_wal_lsn(),restart_lsn)::bigint,
          setting::bigint*1048576,(SELECT max(captured_at) FROM cdc_receipts WHERE stream=$2)
        FROM pg_settings LEFT JOIN pg_replication_slots ON slot_name=$1 AND database=current_database()
        WHERE name='max_slot_wal_keep_size'
        """,
        [opts[:slot_name], opts[:stream]]
      ).rows

    now = System.monotonic_time(:second)
    inactive = if active, do: nil, else: previous[:inactive] || now

    backlog =
      if is_integer(lag) and lag > Keyword.get(opts, :idle_bytes, 16_777_216),
        do: previous[:backlog] || now

    signal(
      :slot,
      %{lag: lag, retained: retained, budget: budget, active: active, last_handoff: last},
      %{status: status}
    )

    if status not in ["reserved", "extended"],
      do: Logger.error("CDC slot continuity at risk (#{status})")

    if inactive, do: alert(:inactive, now - inactive, opts, {30, 120})
    if backlog, do: alert(:capture, now - backlog, opts, {30, 300})
    retention(opts, budget, retained)
    %{inactive: inactive, backlog: backlog}
  end

  defp retention(opts, budget, retained) do
    if budget > 0 and is_integer(retained),
      do: alert(:wal, 100 * retained / budget, opts, {50, 80})

    if budget < 0 != (opts[:retention] == :unbounded), do: Logger.error("CDC WAL policy mismatch")
  end

  defp disk(opts) do
    if monitor = opts[:disk_monitor] do
      %{free_bytes: free, seconds_left: left} = monitor.()
      signal(:disk, %{free_bytes: free, seconds_left: left})

      if left < Keyword.get(opts, :response_seconds, 3600),
        do: Logger.error("CDC disk exhaustion risk")
    end
  end

  defp alert(metric, value, opts, defaults) do
    {warn, critical} = Keyword.get(opts, metric, defaults)

    cond do
      value >= critical -> Logger.error("CDC #{metric} critical")
      value >= warn -> Logger.warning("CDC #{metric} warning")
      true -> :ok
    end
  end
end
