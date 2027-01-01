defmodule GoodBase.Observability.Summary do
  @moduledoc "Superadmin read model for one observed operation and revision, histogram layout 1."
  import Ecto.Query
  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Features
  alias GoodBase.Observability
  alias GoodBase.Observability.{Capacity, Coverage, Reports, Retention, Storage}

  @query [log: false, telemetry_event: nil, timeout: 5_000, queue: false]

  @doc """
  Reads one `:operation`, a `{name, revision}` that a catalog unit names, in
  `[start, end)` of settled UTC minutes (default: the last hour, maximum:
  seven days). `:builds` selects one or two distinct build labels, defaulting
  to this build. `:expected_nodes`, when supplied, must be an independent,
  constant roster for the selected builds together. Coverage never filters out
  observed attempts.

  Each minute of a build is in one of three counts in its report's
  `:minutes`: `recorded` (it wrote a heartbeat for the operation, even with no
  calls), `not_recorded` (it wrote heartbeats only for other operations) or
  `no_collector` (it wrote no heartbeat). Expired minutes are in none of them.
  Minutes with no heartbeat for the operation from any selected build carry
  the `:not_recorded` or `:no_collector` coverage reason.

  `:gaps` gives exact half-open UTC intervals with the same coverage reasons,
  including when the chart groups several minutes into a single point.
  Expired minutes are excluded and their points marked partial, even before cleanup.
  `:answers` says whether the window was recorded, complete and comparable,
  as `GoodBase.Observability.Coverage` defines them for both reports.
  `:service` and `:retention` describe current health, not the historical period.
  Call outside a transaction (`:nested_transaction`). Retry `:busy`, which it
  reports without waiting, after the active report finishes.
  """
  @spec run(term(), keyword()) :: {:ok, map()} | {:error, atom()}
  def run(scope, opts), do: run(scope, opts, false)

  @doc false
  @spec compare(term(), keyword()) :: {:ok, map()} | {:error, atom()}
  def compare(scope, opts), do: run(scope, opts, true)

  @doc """
  The newest minute end a report can read. The writer flushes a closed minute
  up to 10 seconds late and retries for up to 31 seconds more, so a minute
  counts only once a whole minute has passed since it closed.
  """
  @spec settled(DateTime.t()) :: DateTime.t()
  def settled(now \\ DateTime.utc_now(:second)), do: DateTime.add(now, -now.second - 60)

  @doc "The operations catalog units name, in catalog order. Only these can be read."
  @spec operations() :: [Features.Catalog.key()]
  def operations do
    Features.catalog().units |> Enum.flat_map(& &1.operations) |> Enum.uniq()
  end

  defp run(scope, opts, compare?) do
    now = DateTime.utc_now(:second)

    with :ok <- outside_transaction(GoodBase.Repo),
         :ok <- authorize(scope),
         {:ok, window} <- window(opts, settled(now), compare?) do
      read(window, DateTime.add(now, -now.second))
    end
  end

  defp outside_transaction(repo) do
    if repo.in_transaction?(), do: {:error, :nested_transaction}, else: :ok
  rescue
    RuntimeError -> {:error, :unavailable}
  end

  defp authorize(scope) do
    if Scope.superadmin?(scope) and is_binary(scope.user.id) and
         GoodBase.Repo.exists?(
           from(u in User, where: u.id == ^scope.user.id and u.superadmin),
           @query
         ),
       do: :ok,
       else: {:error, :unauthorized}
  rescue
    Ecto.Query.CastError -> {:error, :unauthorized}
    _ in [Postgrex.Error, DBConnection.ConnectionError, RuntimeError] -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp window(opts, settled, compare?) do
    keys = if compare?, do: [:mode, :boundary], else: []

    with true <- Keyword.keyword?(opts),
         {:ok, args} <-
           Keyword.validate(opts, [:operation, :start, :end, :builds, :expected_nodes | keys]),
         true <- args[:operation] in operations(),
         stop = Keyword.get(args, :end, settled),
         true <- minute?(stop) and DateTime.compare(stop, settled) != :gt,
         start = Keyword.get_lazy(args, :start, fn -> DateTime.add(stop, -60, :minute) end),
         true <- minute?(start),
         minutes when minutes in 1..10_080 <- DateTime.diff(stop, start, :minute),
         builds = Keyword.get(args, :builds, [GoodBase.Instrumentation.build_id()]),
         true <- is_list(builds) and length(builds) in 1..2 and Enum.all?(builds, &build?/1),
         true <- Enum.uniq(builds) == builds and roster?(args[:expected_nodes]) do
      window = %{
        operation: args[:operation],
        start: start,
        end: stop,
        builds: builds,
        expected_nodes: args[:expected_nodes],
        point_minutes: width(minutes)
      }

      if compare?,
        do: comparison_window(window, args[:mode], args[:boundary]),
        else: {:ok, window}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp comparison_window(%{builds: [_, _]} = window, :concurrent, nil),
    do: {:ok, Map.put(window, :mode, :concurrent)}

  defp comparison_window(%{builds: [_, _]} = window, :before_after, boundary) do
    if minute?(boundary) and
         DateTime.diff(boundary, window.start) == DateTime.diff(window.end, boundary),
       do: {:ok, Map.merge(window, %{mode: :before_after, boundary: boundary})},
       else: {:error, :invalid_options}
  end

  defp comparison_window(_, _, _), do: {:error, :invalid_options}

  defp minute?(%DateTime{time_zone: "Etc/UTC", second: 0, microsecond: {0, _}}), do: true
  defp minute?(_), do: false

  defp build?(id),
    do: is_binary(id) and byte_size(id) <= 128 and Regex.match?(~r/\A[A-Za-z0-9_.:@+-]+\z/, id)

  defp roster?(nil), do: true

  defp roster?([_ | _] = nodes) do
    nodes == Enum.uniq(nodes) and
      Enum.all?(nodes, fn id ->
        is_binary(id) and byte_size(id) in 1..255 and id != "unknown" and String.valid?(id) and
          not String.contains?(id, <<0>>)
      end)
  end

  defp roster?(_), do: false
  defp width(minutes) when minutes <= 360, do: 1
  defp width(minutes) when minutes <= 2880, do: 15
  defp width(_), do: 60

  defp read(window, closed) do
    config = Application.get_env(:goodbase_observability, Observability, [])
    enabled = config[:enabled] == true and GoodBaseWeb.Telemetry.enabled?()

    case fetch(window, closed) do
      {:ok, rows} ->
        [[_, last | _] | _] = rows
        fresh = not is_nil(last) and DateTime.diff(closed, last, :minute) <= 3
        result = history(window, Enum.map(rows, &row/1), service(enabled, fresh))
        {:ok, Map.merge(result, %{last_heartbeat: last, retention: Retention.health()})}

      :unavailable ->
        {:ok,
         Map.merge(window, %{
           service: service(enabled, nil),
           retention: nil,
           last_heartbeat: nil,
           coverage: :unknown,
           answers: Coverage.unknown(),
           gaps: [],
           reports: nil,
           points: []
         })}

      {:error, _} = error ->
        error
    end
  end

  defp service(false, _), do: :disabled
  defp service(true, nil), do: :unavailable
  defp service(true, false), do: :stale
  defp service(true, true), do: :ready

  # A collector writes a heartbeat for every operation it observes, every
  # minute. For a minute a build has no heartbeat for this operation, one
  # primary key probe bounded to that minute and the build's collectors tells
  # "not recorded" from "no collector". Grouping, not joins, finds those minutes,
  # so stale statistics cannot turn them into a nested loop.
  @bins Enum.map_join(1..61, ", ", &"sum(bins[#{&1}])::bigint")
  @sql """
  WITH pin AS (
    SELECT epoch FROM goodbase_observability.storage_info
    WHERE target_id = $1::text::uuid AND epoch = $2::text::uuid AND version = 1 AND NOT fenced
  ), current_service AS MATERIALIZED (
    SELECT (
      SELECT m.minute FROM goodbase_observability.minutes m
      JOIN goodbase_observability.collectors USING (epoch, collector_id)
      WHERE m.epoch = pin.epoch AND m.metric = 'heartbeat' AND m.outcome = 'unknown'
        AND m.subject = $11 AND m.revision = $12 AND m.layout = 1
        AND m.minute >= #{Capacity.cutoff_sql()} AND m.minute < $8::timestamptz
      ORDER BY m.minute DESC LIMIT 1
    ) AS last_heartbeat FROM pin
  ), grid AS (
    SELECT t AS minute, date_bin($5::int * interval '1 minute', t, $3) AS bucket
    FROM generate_series($3::timestamptz, $4::timestamptz - interval '1 minute',
                         interval '1 minute') t
  ), chosen AS MATERIALIZED (
    SELECT collector_id, node_id, build_id FROM goodbase_observability.collectors
    WHERE epoch = (SELECT epoch FROM pin) AND build_id = ANY($6::text[])
  ), crews AS MATERIALIZED (
    SELECT build_id, array_agg(collector_id) AS ids FROM chosen GROUP BY build_id
  ), window_rows AS MATERIALIZED (
    SELECT date_bin($5::int * interval '1 minute', minute, $3) AS bucket,
           minute, collector_id, count, timed_count, sum_us,
           CASE WHEN metric = 'operation' THEN bins END AS bins,
           CASE WHEN outcome IN ('success','failed','exception','invalid','rejected','accepted','cancelled')
                THEN outcome ELSE 'unknown' END AS outcome,
           metric = 'heartbeat' AS beat, partial, dropped > 0 OR lost_minutes > 0 AS lost
    FROM goodbase_observability.minutes
    WHERE epoch = (SELECT epoch FROM pin)
      AND minute >= greatest($3, #{Capacity.cutoff_sql()}) AND minute < $4
      AND subject = $11 AND revision = $12 AND layout = 1
      AND ((metric = 'heartbeat' AND outcome = 'unknown') OR metric = 'operation')
  ), observed AS MATERIALIZED (
    SELECT w.*, node_id, build_id FROM window_rows w JOIN chosen USING (collector_id)
  ), unrecorded AS MATERIALIZED (
    SELECT minute, build_id FROM (
      SELECT g.minute, b.build_id, false AS beat
      FROM grid g CROSS JOIN unnest($6::text[]) AS b(build_id)
      WHERE g.minute >= #{Capacity.cutoff_sql()}
      UNION ALL
      SELECT minute, build_id, true FROM observed WHERE beat
    ) x GROUP BY minute, build_id HAVING NOT bool_or(beat)
  ), alive AS MATERIALIZED (
    SELECT u.minute, u.build_id FROM unrecorded u JOIN crews USING (build_id)
    CROSS JOIN LATERAL (
      SELECT 1 FROM goodbase_observability.minutes m
      WHERE m.epoch = (SELECT epoch FROM pin) AND m.minute = u.minute
        AND m.collector_id = ANY(crews.ids) AND m.metric = 'heartbeat'
      ORDER BY m.epoch, m.minute LIMIT 1
    ) hit
  ), evidence AS (
    SELECT minute, count(*) FILTER (WHERE beat) AS received,
           count(DISTINCT node_id) FILTER (WHERE beat AND node_id = ANY($7::text[])) AS matched,
           bool_or(beat AND node_id <> ALL($7)) AS unexpected,
           count(*) FILTER (WHERE beat AND node_id <> 'unknown') >
             count(DISTINCT node_id) FILTER (WHERE beat AND node_id <> 'unknown') AS overlap,
           count(DISTINCT collector_id) > count(*) FILTER (WHERE beat) AS orphan,
           bool_or(partial) AS partial, bool_or(lost) AS lost,
           CASE WHEN $10::timestamptz IS NULL THEN
             count(DISTINCT build_id) FILTER (WHERE NOT beat AND count > 0 AND outcome IN ('success','failed','exception')) = 2
           ELSE bool_and(build_id = CASE WHEN minute < $10 THEN $6[1] ELSE $6[2] END) END AS eligible
    FROM observed GROUP BY minute
  ), gaps AS MATERIALIZED (
    SELECT reason, range_agg(tstzrange(start_minute, end_minute, '[)')) AS spans
    FROM pin JOIN goodbase_observability.invalidations USING (epoch)
    LEFT JOIN goodbase_observability.collectors USING (epoch, collector_id)
    WHERE start_minute < $4 AND end_minute > $3
      AND (collector_id = '00000000-0000-0000-0000-000000000000' OR build_id = ANY($6))
    GROUP BY reason
  ), assessed AS (
    SELECT bucket, minute, received, eligible, minute >= #{Capacity.cutoff_sql()} AS kept,
      concat_ws(',',
        CASE WHEN $7 IS NULL THEN 'no_roster' END,
        CASE WHEN coalesce(matched, 0) < cardinality($7) THEN 'missing_node' END,
        CASE WHEN unexpected THEN 'unexpected_node' END,
        CASE WHEN overlap THEN 'overlap' END,
        CASE WHEN orphan THEN 'missing_heartbeat' END,
        CASE WHEN partial THEN 'partial' END,
        CASE WHEN lost THEN 'loss' END,
        CASE WHEN minute < #{Capacity.cutoff_sql()} THEN 'expired'
             WHEN evidence.minute IS NULL AND up.minute IS NOT NULL THEN 'not_recorded'
             WHEN evidence.minute IS NULL THEN 'no_collector' END,
        (SELECT string_agg(reason, ',' ORDER BY reason) FROM gaps WHERE spans @> grid.minute)
      ) AS reasons
    FROM grid LEFT JOIN evidence USING (minute)
    LEFT JOIN (SELECT DISTINCT minute FROM alive) up USING (minute)
  ), points AS (
    SELECT bucket, sum(received)::bigint AS received, array_agg(reasons ORDER BY minute) AS reasons,
           count(*) FILTER (WHERE kept) AS kept
    FROM assessed GROUP BY bucket
  ), candidates AS (
    SELECT minute FROM assessed WHERE $9::boolean AND eligible AND reasons = ''
  ), paired AS (
    SELECT a.minute FROM candidates a JOIN candidates b
      ON b.minute = CASE WHEN $10 IS NULL THEN a.minute
                         ELSE $10 + ($10 - a.minute) - interval '1 minute' END
  ), tagged AS (
    SELECT o.*, p.minute IS NOT NULL AS paired FROM observed o LEFT JOIN paired p USING (minute)
  ), totals AS (
    SELECT bucket, paired, build_id, outcome, sum(count)::bigint AS attempts, sum(timed_count)::bigint AS timed,
           sum(sum_us)::bigint AS sum_us, ARRAY[#{@bins}] AS bins
    FROM tagged WHERE NOT beat GROUP BY bucket, paired, build_id, outcome
    UNION ALL
    -- Recorded minutes per build: outcome NULL.
    SELECT bucket, paired, build_id, NULL, count(DISTINCT minute), NULL, NULL, NULL
    FROM tagged WHERE beat GROUP BY bucket, paired, build_id
    UNION ALL
    -- Minutes a build wrote heartbeats for other operations only: outcome ''.
    SELECT date_bin($5::int * interval '1 minute', minute, $3), false, build_id, '', count(*),
           NULL, NULL, NULL
    FROM alive GROUP BY 1, 3
  )
  SELECT p.bucket, last_heartbeat, coalesce(received, 0), reasons, kept,
         build_id, outcome, attempts, timed, sum_us, bins, coalesce(paired, false)
  FROM current_service CROSS JOIN points p
  LEFT JOIN totals USING (bucket)
  ORDER BY p.bucket
  """

  defp fetch(window, closed) do
    {name, revision} = window.operation

    with repo when not is_nil(repo) <- Storage.repo(),
         {:ok, %{repo: ^repo} = target} <- Storage.resolve(),
         :ok <- outside_transaction(repo),
         params = [
           target.target_id,
           target.epoch,
           window.start,
           window.end,
           window.point_minutes,
           window.builds,
           window.expected_nodes,
           closed,
           Map.has_key?(window, :mode),
           window[:boundary],
           name,
           revision
         ],
         {:ok, %{rows: [_ | _] = rows}} <- repo.transact(fn -> query(repo, params) end, @query) do
      {:ok, rows}
    else
      {:error, reason} = error when reason in [:busy, :nested_transaction] -> error
      _ -> :unavailable
    end
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError, RuntimeError] -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  defp query(repo, params) do
    repo.query!("SELECT set_config('statement_timeout', '4500', true)", [], @query)

    with :ok <- Coverage.lock(repo, 0), do: repo.query(@sql, params, @query)
  end

  defp row([bucket, _, received, reasons, kept, build, outcome, count, timed, sum, bins, paired]) do
    %{
      bucket: bucket,
      received: received,
      reasons: reasons,
      kept: kept,
      build: build,
      outcome: outcome,
      count: count,
      timed: timed,
      sum_us: sum,
      bins: bins,
      paired: paired
    }
  end

  defp history(window, rows, service) do
    buckets = Enum.chunk_by(rows, & &1.bucket)
    points = Enum.map(buckets, &point(window, &1))
    gaps = Coverage.intervals(window.start, Enum.flat_map(buckets, &hd(&1).reasons))
    kept = Enum.sum_by(buckets, &hd(&1).kept)
    recorded = Enum.any?(points, &(&1.heartbeats > 0))

    result =
      Map.merge(window, %{
        service: service,
        gaps: gaps,
        coverage: Coverage.combine(Enum.map(points, & &1.coverage)),
        answers: Coverage.answers(recorded, points |> Enum.flat_map(& &1.reasons) |> Enum.uniq()),
        reports: reports(window, rows, kept),
        points: points
      })

    if window[:mode] do
      paired = Enum.filter(rows, & &1.paired)
      [left, _] = window.builds

      Map.merge(result, %{
        matched: Map.new(window.builds, &{&1, summarize(window, paired, &1)}),
        minutes: Enum.sum(for %{build: ^left, outcome: nil, count: n} <- paired, do: n)
      })
    else
      result
    end
  end

  defp point(
         window,
         [%{bucket: start, received: received, reasons: codes, kept: kept} | _] = rows
       ) do
    reasons = Coverage.reasons(codes)

    %{
      start: start,
      end: DateTime.add(start, length(codes), :minute),
      heartbeats: received,
      reasons: reasons,
      coverage: Coverage.point(reasons),
      reports: reports(window, rows, kept)
    }
  end

  defp reports(window, rows, kept) do
    for build <- window.builds, into: %{} do
      recorded = Enum.sum(for %{build: ^build, outcome: nil, count: n} <- rows, do: n)
      other = Enum.sum(for %{build: ^build, outcome: "", count: n} <- rows, do: n)
      minutes = %{recorded: recorded, not_recorded: other, no_collector: kept - recorded - other}
      {build, Map.put(summarize(window, rows, build), :minutes, minutes)}
    end
  end

  defp summarize(%{operation: {name, revision}}, rows, build) do
    totals =
      for %{build: ^build, outcome: outcome} = row <- rows, outcome not in [nil, ""] do
        %{
          metric: "operation",
          subject: name,
          revision: revision,
          layout: 1,
          outcome: outcome,
          count: row.count,
          timed_count: row.timed,
          sum_us: row.sum_us,
          bins: row.bins
        }
      end

    {:ok, report} = Reports.summarize(totals)
    report
  end
end
