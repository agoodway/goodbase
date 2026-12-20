defmodule GoodBase.Runtime.Production.Audit.Maintenance do
  @moduledoc """
  Explicit operator jobs. Use a separately privileged Repo session. The
  application insert role needs neither SELECT on the ledger nor DDL rights.
  """

  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.Audit.Store

  @opts [log: false, telemetry_event: nil]

  @doc """
  Provision today through the requested UTC horizon and drop only whole
  partitions whose upper bound is at least 90 days old. Run daily as owner.
  """
  @spec partitions(1..90) :: :ok | {:error, :audit_unavailable}
  def partitions(days_ahead \\ 7) when days_ahead in 1..90 do
    with :ok <- provision(days_ahead), do: retain()
  end

  defp provision(days_ahead) do
    Store.transaction(
      fn ->
        Repo.query!("SET LOCAL lock_timeout = '50ms'", [], @opts)

        Repo.query!(
          """
          SELECT runtime_access_partition((now() AT TIME ZONE 'UTC')::date + n)
          FROM generate_series(0, $1::integer) n
          """,
          [days_ahead],
          Keyword.put(@opts, :timeout, 10_000)
        )

        :ok
      end,
      12_000
    )
  end

  defp retain do
    Store.transaction(
      fn ->
        Repo.query!("SET LOCAL lock_timeout = '50ms'", [], @opts)

        Repo.query!(
          "DELETE FROM runtime_ingress_denials WHERE at < (statement_timestamp() AT TIME ZONE 'UTC') - interval '90 days'",
          [],
          @opts
        )

        Repo.query!(
          """
          DO $retention$
          DECLARE
            child record;
            day_utc date;
          BEGIN
            FOR child IN
              SELECT c.oid, c.relname, pg_get_expr(c.relpartbound, c.oid) AS bounds
              FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
              WHERE i.inhparent = 'runtime_access_events'::regclass
                AND c.relname ~ '^runtime_access_events_[0-9]{8}$'
            LOOP
              day_utc := to_date(right(child.relname, 8), 'YYYYMMDD');
              IF day_utc + 1 <= (now() AT TIME ZONE 'UTC')::date - 90 AND
                 child.bounds = format('FOR VALUES FROM (%L) TO (%L)',
                                       day_utc::timestamp, (day_utc + 1)::timestamp) THEN
                LOCK TABLE ONLY runtime_access_events IN ACCESS EXCLUSIVE MODE NOWAIT;
                EXECUTE format('DROP TABLE %s', child.oid::regclass);
              END IF;
            END LOOP;
          END
          $retention$
          """,
          [],
          Keyword.put(@opts, :timeout, 10_000)
        )

        :ok
      end,
      25_000
    )
  end

  @doc "Close up to 100 orphaned attempts with a minimal interrupted row, including after restart."
  @spec reconcile() :: {:ok, non_neg_integer()} | {:error, :audit_unavailable}
  def reconcile do
    Store.transaction(
      fn ->
        [[lower, upper]] =
          Repo.query!(
            """
            SELECT through_at - interval '1 minute',
                   (statement_timestamp() AT TIME ZONE 'UTC') - interval '30 seconds'
            FROM runtime_audit_progress WHERE singleton FOR UPDATE
            """,
            [],
            @opts
          ).rows

        candidates =
          Repo.query!(
            """
            SELECT a.request_id, a.operation, a.at
            FROM runtime_access_events a
            WHERE a.disposition = 'attempt' AND a.at BETWEEN $1 AND $2
              AND NOT EXISTS (
                SELECT FROM runtime_access_events t
                WHERE t.request_id = a.request_id AND t.disposition <> 'attempt' AND t.at >= $1
              )
            ORDER BY a.at, a.request_id
            LIMIT 100
            """,
            [lower, upper],
            Keyword.put(@opts, :timeout, 5_000)
          )

        through =
          if candidates.num_rows == 100, do: List.last(List.last(candidates.rows)), else: upper

        Repo.query!(
          "UPDATE runtime_audit_progress SET through_at = $1 WHERE singleton",
          [through],
          @opts
        )

        interrupt(candidates.rows)
      end,
      6_000
    )
  end

  defp interrupt([]), do: {:ok, 0}

  defp interrupt([[_, _, earliest] | _] = rows) do
    {ids, operations} = Enum.unzip(for [id, op, _] <- rows, do: {id, op})
    Store.lock!()
    Store.capacity!()

    result =
      Repo.query!(
        """
        INSERT INTO runtime_access_events (request_id, operation, disposition, reason)
        SELECT a.request_id, a.operation, 'interrupted', 'interrupted'
        FROM unnest($1::text[], $2::text[]) AS a(request_id, operation)
        WHERE NOT EXISTS (
          SELECT FROM runtime_access_events t
          WHERE t.request_id = a.request_id AND t.disposition <> 'attempt' AND t.at >= $3
        )
        """,
        [ids, operations, earliest],
        Keyword.put(@opts, :timeout, 500)
      )

    Store.capacity!()
    {:ok, result.num_rows}
  end
end
