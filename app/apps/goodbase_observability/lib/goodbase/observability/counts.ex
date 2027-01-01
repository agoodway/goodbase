defmodule GoodBase.Observability.Counts do
  @moduledoc """
  Production counts for the units report, read from the recorded minutes.

  Minutes are whole UTC minutes inside `[from, to)` that retention still keeps
  and the writer has had time to flush: a minute counts only once a full minute
  has passed since it closed, because the writer flushes up to 10 seconds after
  a minute closes and retries for up to 31 seconds more. So the minute counts
  can sum to less than the window.

  A bucket's coverage describes its interval across all builds. `:complete`:
  every minute has a heartbeat for the operation, without loss, partial
  minutes or a missing expected node. `:unknown`: two collectors claimed the
  same node or a node outside `expected_nodes` reported, so the counts may be
  too high as well as too low. `:partial` otherwise. Without
  `expected_nodes`, a node that stops while another keeps writing goes
  unnoticed, so each operation's `answers` (see
  `GoodBase.Observability.Coverage`) say `complete: :unknown`.

  All requested operations are read in one query, after one statement that
  sets the timeouts and the report lock, which waits up to 2 seconds while
  `GoodBase.Observability.Summary` holds it. Cost grows with
  the rows read and the buckets returned. With 5,000,000 rows from 32 busy
  operations on three nodes, an hour in minute buckets takes about 0.2 seconds
  and a day in hourly buckets about 3. A week exceeds the 4.5 second limit and
  returns `{:error, :unavailable}`, so ask for at most a day.

  Without a valid storage target it returns `{:error, :not_configured}`. With
  collection turned off but a target configured, it still reads the minutes
  already recorded.
  """
  @behaviour GoodBase.Features.Counts

  alias GoodBase.Observability
  alias GoodBase.Observability.{Capacity, Coverage, Histogram, Storage}

  @query [log: false, telemetry_event: nil, timeout: 5_000, queue: false]
  @outcomes Map.new(
              GoodBase.Instrumentation.outcomes() ++ [:exception],
              &{Atom.to_string(&1), &1}
            )
  @lock_wait 2_000
  @max_revision 2_147_483_647
  @minute 60_000_000

  @impl true
  def counts(keys, window) do
    with {:ok, keys} <- keys(keys),
         {:ok, from, to, seconds} <- window(window),
         {:ok, rows} <- fetch(keys, from, to, seconds) do
      {:ok, collect(keys, rows)}
    else
      {:error, :invalid_configuration} -> {:error, :not_configured}
      _ -> {:error, :unavailable}
    end
  end

  defp keys(keys) when is_list(keys) do
    if Enum.all?(keys, &key?/1), do: {:ok, Enum.uniq(keys)}, else: :error
  end

  defp keys(_), do: :error

  defp key?({name, revision}) do
    is_binary(name) and byte_size(name) in 1..80 and String.valid?(name) and
      is_integer(revision) and revision in 1..@max_revision
  end

  defp key?(_), do: false

  defp window(%{
         from: %DateTime{time_zone: "Etc/UTC"} = from,
         to: %DateTime{time_zone: "Etc/UTC"} = to,
         bucket_seconds: seconds
       })
       when is_integer(seconds) and seconds > 0 and rem(seconds, 60) == 0 do
    first =
      from
      |> DateTime.to_unix(:microsecond)
      |> Kernel.+(@minute - 1)
      |> Integer.floor_div(@minute)

    stop = to |> DateTime.to_unix(:microsecond) |> Integer.floor_div(@minute)
    {:ok, DateTime.from_unix!(first * 60), DateTime.from_unix!(stop * 60), seconds}
  end

  defp window(_), do: :error

  @bins Enum.map_join(1..61, ", ", &"sum(bins[#{&1}])::bigint")
  @flags ~w(no_roster missing_node unexpected_node overlap partial loss not_recorded no_collector)
  @reasons "concat_ws(',', " <>
             Enum.map_join(@flags, ", ", &"CASE WHEN bool_or(#{&1}) THEN '#{&1}' END") <> ")"
  # Every intermediate set is built by grouping, never by joining two sets the
  # planner may misjudge. A minute missing a heartbeat costs one primary key
  # probe, bounded to that minute, to learn whether any collector wrote one.
  @sql """
  WITH pin AS (
    SELECT epoch FROM goodbase_observability.storage_info
    WHERE target_id = $1::text::uuid AND epoch = $2::text::uuid AND version = 1 AND NOT fenced
  ), span AS (
    SELECT greatest($3::timestamptz, #{Capacity.cutoff_sql()}) AS first,
           least($4::timestamptz, date_trunc('minute', now(), 'UTC') - interval '1 minute') AS stop
  ), keys AS (
    SELECT DISTINCT subject, revision FROM unnest($6::text[], $7::int[]) AS k(subject, revision)
  ), grid AS (
    SELECT t AS minute, date_bin($5::int * interval '1 second', t, $3::timestamptz) AS bucket
    FROM span, generate_series(span.first, span.stop - interval '1 minute', interval '1 minute') t
  ), known AS MATERIALIZED (
    SELECT collector_id, node_id, build_id FROM goodbase_observability.collectors
    WHERE epoch = (SELECT epoch FROM pin)
  ), beats AS MATERIALIZED (
    SELECT subject, revision, minute, collector_id,
           partial, dropped > 0 OR lost_minutes > 0 AS lost
    FROM goodbase_observability.minutes
    WHERE metric = 'heartbeat' AND outcome = 'unknown' AND subject = ANY($6::text[]) AND layout = 1
      AND epoch = (SELECT epoch FROM pin)
      AND minute >= (SELECT first FROM span) AND minute < (SELECT stop FROM span)
  ), calls AS MATERIALIZED (
    SELECT subject, revision, date_bin($5::int * interval '1 second', minute, $3::timestamptz) AS bucket,
           collector_id,
           CASE WHEN outcome = ANY($9::text[]) THEN outcome ELSE 'unknown' END AS outcome,
           sum(count)::bigint AS n
    FROM goodbase_observability.minutes
    WHERE metric = 'operation' AND subject = ANY($6::text[]) AND layout = 1 AND count > 0
      AND epoch = (SELECT epoch FROM pin)
      AND minute >= (SELECT first FROM span) AND minute < (SELECT stop FROM span)
    GROUP BY 1, 2, 3, 4, 5
  ), histograms AS (
    SELECT subject, revision, ARRAY[#{@bins}] AS bins
    FROM goodbase_observability.minutes
    WHERE metric = 'operation' AND subject = ANY($6::text[]) AND layout = 1 AND timed_count > 0
      AND epoch = (SELECT epoch FROM pin)
      AND minute >= (SELECT first FROM span) AND minute < (SELECT stop FROM span)
    GROUP BY 1, 2
  ), lost AS MATERIALIZED (
    SELECT range_agg(tstzrange(start_minute, end_minute, '[)')) AS spans
    FROM goodbase_observability.invalidations
    WHERE epoch = (SELECT epoch FROM pin)
      AND end_minute > (SELECT first FROM span) AND start_minute < (SELECT stop FROM span)
  ), nodes AS (
    SELECT subject, revision, minute, node_id, count(*) AS n, bool_or(partial) AS partial,
           bool_or(lost) AS lost
    FROM beats JOIN known USING (collector_id) JOIN keys USING (subject, revision)
    GROUP BY 1, 2, 3, 4
  ), evidence AS MATERIALIZED (
    SELECT subject, revision, minute, bool_or(partial) AS partial, bool_or(lost) AS lost,
           bool_or(n > 1 AND node_id <> 'unknown') AS overlap,
           bool_or(node_id <> ALL($8::text[])) AS unexpected,
           count(*) FILTER (WHERE node_id = ANY($8::text[])) AS matched
    FROM nodes GROUP BY 1, 2, 3
  ), uncovered AS MATERIALIZED (
    SELECT minute FROM (
      SELECT minute, 0 AS n FROM grid
      UNION ALL
      SELECT minute, 1 FROM evidence
    ) x GROUP BY minute HAVING sum(n) < (SELECT count(*) FROM keys)
  ), alive AS MATERIALIZED (
    SELECT u.minute FROM uncovered u CROSS JOIN LATERAL (
      SELECT 1 FROM goodbase_observability.minutes m
      WHERE m.epoch = (SELECT epoch FROM pin) AND m.minute = u.minute AND m.metric = 'heartbeat'
      ORDER BY m.epoch, m.minute LIMIT 1
    ) hit
  ), states AS MATERIALIZED (
    SELECT k.subject, k.revision, g.bucket,
           CASE WHEN e.minute IS NOT NULL THEN 0 WHEN a.minute IS NOT NULL THEN 1 ELSE 2 END AS state,
           $8::text[] IS NULL AS no_roster,
           coalesce(e.matched, 0) < cardinality($8::text[]) AS missing_node,
           e.unexpected AS unexpected_node, e.overlap, e.partial,
           e.lost OR coalesce((SELECT spans @> g.minute FROM lost), false) AS loss,
           e.minute IS NULL AND a.minute IS NOT NULL AS not_recorded,
           e.minute IS NULL AND a.minute IS NULL AS no_collector
    FROM keys k CROSS JOIN grid g
    LEFT JOIN evidence e ON e.subject = k.subject AND e.revision = k.revision AND e.minute = g.minute
    LEFT JOIN alive a ON a.minute = g.minute
  ), coverage AS (
    SELECT subject, revision, bucket, #{@reasons} AS reasons FROM states GROUP BY 1, 2, 3
  ), present AS (
    SELECT subject, revision, bucket, build_id, outcome, sum(n)::bigint AS n FROM (
      SELECT subject, revision, collector_id,
             date_bin($5::int * interval '1 second', minute, $3::timestamptz) AS bucket,
             NULL::text AS outcome, NULL::bigint AS n
      FROM beats GROUP BY 1, 2, 3, 4
      UNION ALL
      SELECT subject, revision, collector_id, bucket, outcome, n FROM calls
    ) x JOIN known USING (collector_id) JOIN keys USING (subject, revision)
    GROUP BY 1, 2, 3, 4, 5
  )
  SELECT 'bucket', subject, revision, bucket, build_id, reasons, outcome, n, NULL::bigint[],
         NULL::bigint, NULL::bigint, NULL::bigint
  FROM present JOIN coverage USING (subject, revision, bucket)
  UNION ALL
  SELECT 'minutes', subject, revision, NULL, NULL, #{@reasons}, NULL, NULL, NULL,
         count(*) FILTER (WHERE state = 0), count(*) FILTER (WHERE state = 1),
         count(*) FILTER (WHERE state = 2)
  FROM states GROUP BY subject, revision
  UNION ALL
  SELECT 'p95', subject, revision, NULL, NULL, NULL, NULL, NULL, bins, NULL, NULL, NULL
  FROM histograms JOIN keys USING (subject, revision)
  """

  defp fetch([], _, _, _), do: {:ok, []}

  defp fetch(keys, from, to, seconds) do
    {names, revisions} = Enum.unzip(keys)

    with {:ok, %{repo: repo} = target} <- Storage.resolve(),
         ^repo <- Storage.repo(),
         false <- repo.in_transaction?() do
      params = [
        target.target_id,
        target.epoch,
        from,
        to,
        seconds,
        names,
        revisions,
        roster(),
        Map.keys(@outcomes)
      ]

      repo.transact(fn -> query(repo, params) end, @query)
    end
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError, RuntimeError] -> :error
  catch
    :exit, _ -> :error
  end

  defp query(repo, params) do
    # Statistics from before a large fill make the planner sort half a million
    # rows to group them. Hashing needs no order, so sorting is off for this read.
    repo.query!(
      """
      SELECT set_config('statement_timeout', '4500', true), set_config('enable_sort', 'off', true)
      """,
      [],
      @query
    )

    with :ok <- Coverage.lock(repo, @lock_wait),
         {:ok, %{rows: rows}} <- repo.query(@sql, params, @query),
         do: {:ok, rows}
  end

  defp roster do
    nodes = Application.get_env(:goodbase_observability, Observability, [])[:expected_nodes]
    if is_list(nodes) and nodes != [] and Enum.all?(nodes, &is_binary/1), do: nodes
  end

  defp collect(keys, rows) do
    empty = %{
      buckets: %{},
      p95_us: nil,
      minutes: %{recorded: 0, not_recorded: 0, no_collector: 0},
      answers: Coverage.unknown()
    }

    entries = Enum.reduce(rows, Map.new(keys, &{&1, empty}), &add/2)

    Map.new(entries, fn {key, entry} ->
      buckets =
        entry.buckets |> Map.values() |> Enum.sort_by(&{DateTime.to_unix(&1.at), &1.build_id})

      {key, %{entry | buckets: buckets}}
    end)
  end

  defp add(["bucket", name, revision, at, build, codes, outcome, n | _], acc) do
    update_in(acc, [{name, revision}, :buckets], fn buckets ->
      bucket =
        Map.get(buckets, {at, build}, %{
          at: at,
          build_id: build,
          coverage: Coverage.bounds(Coverage.reasons([codes])),
          outcomes: %{}
        })

      bucket =
        if outcome,
          do: put_in(bucket, [:outcomes, Map.fetch!(@outcomes, outcome)], n),
          else: bucket

      Map.put(buckets, {at, build}, bucket)
    end)
  end

  defp add(["minutes", name, revision, _, _, codes, _, _, _, recorded, unrecorded, missing], acc) do
    minutes = %{recorded: recorded, not_recorded: unrecorded, no_collector: missing}
    answers = Coverage.answers(recorded > 0, Coverage.reasons([codes]))
    update_in(acc, [{name, revision}], &%{&1 | minutes: minutes, answers: answers})
  end

  defp add(["p95", name, revision, _, _, _, _, _, bins | _], acc) do
    put_in(acc, [{name, revision}, :p95_us], p95(bins))
  end

  defp p95(bins) do
    case Enum.sum(bins) do
      0 ->
        nil

      timed ->
        rank = div(timed * 95 + 99, 100)

        case bins |> Enum.scan(&+/2) |> Enum.find_index(&(&1 >= rank)) |> Histogram.bound() do
          :over_80s -> :overflow
          bound -> bound
        end
    end
  end
end
