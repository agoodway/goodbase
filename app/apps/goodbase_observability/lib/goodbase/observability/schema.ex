defmodule GoodBase.Observability.Schema do
  @moduledoc "Checks the pinned PostgreSQL destination and the minimum compatible storage layout."

  @initial 20_261_227_000_000
  @scoped 20_261_227_000_100
  @capacity 20_261_227_000_300
  @live_bytes 20_261_227_000_500
  @query [log: false, telemetry_event: nil, timeout: 1_000]

  @doc "Only an empty namespace or a verified predecessor may be migrated."
  @spec status(map()) :: atom()
  def status(target) do
    expected = "goodbase_observability:#{target.target_id}:#{target.epoch}"

    sql = """
    SELECT lower(obj_description(n.oid, 'pg_namespace')),
           EXISTS (SELECT FROM pg_class c JOIN pg_namespace p ON p.oid = c.relnamespace
                   WHERE p.nspname = 'public' AND c.relname = 'accounts'),
           EXISTS (SELECT FROM pg_depend d WHERE d.refclassid = 'pg_namespace'::regclass
                   AND d.refobjid = n.oid AND d.deptype = 'n'),
           (SELECT count(*) FROM pg_class c WHERE c.relnamespace = n.oid
            AND c.relkind = 'r' AND c.relname IN ('storage_info', 'schema_migrations'))
    FROM pg_namespace n WHERE n.nspname = 'goodbase_observability'
    """

    case target.repo.query!(sql, [], @query).rows do
      [] -> :unprovisioned
      [[_, true, _, _]] when target.mode == :database -> :wrong_target
      [[^expected, _, false, 0]] -> :pending
      [[^expected, _, _, 2]] -> check_layout(target)
      [[^expected, _, _, _]] -> :incompatible_schema
      _ -> :wrong_target
    end
  rescue
    _ -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  @doc "Holds the epoch row against a concurrent fence until the transaction ends."
  @spec lock(map()) :: atom()
  def lock(%{repo: repo} = target) do
    true = repo.in_transaction?()
    identity(target, " FOR SHARE NOWAIT")
  end

  defp identity(%{repo: repo, target_id: id, epoch: epoch}, lock) do
    sql =
      "SELECT target_id::text, epoch::text, version, fenced FROM goodbase_observability.storage_info"

    case repo.query(sql <> lock, [], @query) do
      {:ok, %{rows: [[^id, ^epoch, 1, false]]}} -> :ready
      {:ok, %{rows: [[^id, ^epoch, _, true]]}} -> :fenced
      {:ok, %{rows: [[^id, ^epoch, _, false]]}} -> :incompatible_schema
      {:ok, _} -> :wrong_target
      {:error, _} -> :unavailable
    end
  end

  defp check_layout(%{repo: repo} = target) do
    with :ready <- identity(target, "") do
      sql =
        "SELECT version FROM goodbase_observability.schema_migrations ORDER BY version LIMIT 4"

      case repo.query!(sql, [], @query).rows do
        [[@initial]] -> verify_constraints(repo, :pending)
        [[@initial], [@scoped]] -> verify_constraints(repo, :scoped)
        [[@initial], [@scoped], [@capacity]] -> verify_capacity(repo, :pending)
        [[@initial], [@scoped], [@capacity], [@live_bytes]] -> verify_capacity(repo, :ready)
        _ -> :incompatible_schema
      end
    end
  end

  defp verify_capacity(repo, result) do
    with :ready <- verify_constraints(repo, :ready) do
      sql = "SELECT singleton FROM goodbase_observability.capacity WHERE singleton"

      if repo.query!(sql, [], @query).rows == [[true]] and
           (result == :pending or accounting?(repo)),
         do: result,
         else: :incompatible_schema
    end
  end

  defp accounting?(repo) do
    sql = """
    SELECT EXISTS (SELECT FROM pg_constraint
      WHERE conrelid = 'goodbase_observability.capacity'::regclass
        AND conname = 'capacity_live_bytes' AND convalidated), count(*)
    FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
    WHERE c.relnamespace = 'goodbase_observability'::regnamespace
      AND t.tgenabled IN ('O','A') AND NOT t.tgisinternal
      AND ((c.relname = 'capacity' AND t.tgname = 'account_live_bytes') OR
           (c.relname IN ('collectors','receipts','invalidations') AND
            t.tgname IN ('account_live_bytes','release_live_bytes')))
    """

    repo.query!(sql, [], @query).rows == [[true, 7]]
  end

  @keys %{
    "schema_migrations" => ~w(version),
    "storage_info" => ~w(singleton),
    "collectors" => ~w(epoch collector_id),
    "minutes" => ~w(epoch minute collector_id metric subject outcome revision layout),
    "receipts" => ~w(epoch batch_id),
    "invalidations" => ~w(epoch collector_id start_minute end_minute)
  }
  @checks ~w(storage_info.storage_info_singleton collectors.collector_identifiers
             minutes.minute_dimensions minutes.minute_counters minutes.minute_histogram
             invalidations.invalidation_interval)
  @scope_checks ~w(collectors.collector_identity invalidations.invalidation_scope)

  defp verify_constraints(repo, status) do
    sql = """
    SELECT c.relname::text, k.conname::text, k.contype = 'p',
           ARRAY(SELECT a.attname::text FROM unnest(k.conkey) WITH ORDINALITY AS cols(num, pos)
                 JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = cols.num ORDER BY pos)
    FROM pg_constraint k JOIN pg_class c ON c.oid = k.conrelid
    LEFT JOIN pg_index i ON i.indexrelid = k.conindid
    WHERE c.relnamespace = 'goodbase_observability'::regnamespace AND c.relkind = 'r'
      AND k.convalidated AND (k.contype = 'c' OR (k.contype = 'p' AND i.indisvalid AND i.indimmediate))
    """

    rows = repo.query!(sql, [], @query).rows
    keys = for [table, _, true, columns] <- rows, into: %{}, do: {table, columns}
    checks = for [table, name, false, _] <- rows, do: table <> "." <> name

    {expected, required, result} =
      case status do
        :pending ->
          {@keys, @checks, :pending}

        :scoped ->
          {@keys, @checks ++ @scope_checks, :pending}

        :ready ->
          {Map.put(@keys, "capacity", ["singleton"]),
           @checks ++ @scope_checks ++ ["capacity.capacity_singleton"], :ready}
      end

    if Map.take(keys, Map.keys(expected)) == expected and required -- checks == [] and
         indexed?(repo),
       do: result,
       else: :incompatible_schema
  end

  defp indexed?(repo) do
    sql = """
    SELECT EXISTS (
      SELECT FROM pg_index i
      WHERE i.indrelid = 'goodbase_observability.minutes'::regclass
        AND i.indisvalid AND i.indpred IS NULL AND i.indexprs IS NULL
        AND ARRAY(SELECT a.attname::text FROM unnest(i.indkey) WITH ORDINALITY AS cols(num, pos)
                  JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = cols.num
                  WHERE pos <= i.indnkeyatts ORDER BY pos)
            = ARRAY['metric', 'subject', 'minute', 'collector_id']
    )
    """

    repo.query!(sql, [], @query).rows == [[true]]
  end
end
