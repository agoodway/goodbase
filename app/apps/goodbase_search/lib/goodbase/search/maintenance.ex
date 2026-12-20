defmodule GoodBase.Search.Maintenance do
  @moduledoc """
  Run maintenance on a running release with `bin/goodbase rpc`, for example:

      bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.check())'
      bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.status(MyApp.Search.Products))'
      bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.reindex(MyApp.Search.Products))'
      bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.reconcile(MyApp.Search.Products))'

  Only migration generation (`mix goodbase.search.gen.migration`) is limited
  to a development checkout. Nothing here changes schema at startup.
  """
  alias GoodBase.Repo
  alias GoodBase.Search.Catalog
  alias GoodBase.Search.Indexing.{Drainer, Pipeline, Scheduled, Store, Target}
  alias GoodBase.Search.{Metrics, Operations, Vectors}

  @doc """
  Returns reviewable SQL for automatic tracking: `%{up: [...], down: [...],
  signature: hash}`. Triggers only record identity, generation, deletion and
  dependency invalidation.
  """
  def tracking_sql(module) do
    target = Target.new!(module)

    unless target.kind == :resource and target.index.track == :automatic,
      do: raise(ArgumentError, "#{inspect(module)} does not use automatic tracking")

    %{schema: schema, pk: pk, index: index, key: key} = target
    column = &quote_ident(schema.__schema__(:field_source, &1))
    pk_col = column.(pk)

    account =
      if index.account,
        do: &"#{&1}.#{column.(index.account)}::uuid",
        else: fn _ -> "NULL::uuid" end

    watched = Enum.map(index.watch, column)
    fun = "goodbase_search_track_#{key}"

    main = """
    CREATE OR REPLACE FUNCTION #{fun}() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP = 'DELETE' THEN
        PERFORM goodbase_search_request('#{key}', #{account.("OLD")}, OLD.#{pk_col}::text, true, false);
        RETURN OLD;
      END IF;
      IF TG_OP = 'UPDATE' THEN
        IF ROW(#{row("OLD", watched)}) IS NOT DISTINCT FROM ROW(#{row("NEW", watched)}) THEN
          RETURN NEW;
        END IF;
        IF #{account.("OLD")} IS DISTINCT FROM #{account.("NEW")} OR OLD.#{pk_col} IS DISTINCT FROM NEW.#{pk_col} THEN
          PERFORM goodbase_search_request('#{key}', #{account.("OLD")}, OLD.#{pk_col}::text, true, false);
        END IF;
      END IF;
      PERFORM goodbase_search_request('#{key}', #{account.("NEW")}, NEW.#{pk_col}::text, false, false);
      RETURN NEW;
    END
    $$
    """

    trigger = fn name, table, function ->
      """
      CREATE OR REPLACE TRIGGER #{name} AFTER INSERT OR UPDATE OR DELETE ON #{quote_ident(table)}
      FOR EACH ROW EXECUTE FUNCTION #{function}()
      """
    end

    dependencies =
      for dep <- index.dependencies,
          {dep_fun, name, table, parent, fields} <- watches(schema, key, dep) do
        invalidate =
          &"PERFORM goodbase_search_invalidate('#{key}', '#{name}', #{&1}.#{parent}::text);"

        old_parent =
          if dep.cardinality == :many_to_many do
            "IF OLD.#{parent} IS DISTINCT FROM NEW.#{parent} THEN #{invalidate.("OLD")} END IF;"
          else
            invalidate.("OLD")
          end

        body = """
        CREATE OR REPLACE FUNCTION #{dep_fun}() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          IF TG_OP = 'DELETE' THEN
            #{invalidate.("OLD")}
            RETURN OLD;
          END IF;
          IF TG_OP = 'UPDATE' THEN
            IF ROW(#{row("OLD", fields)}) IS NOT DISTINCT FROM ROW(#{row("NEW", fields)}) THEN
              RETURN NEW;
            END IF;
            #{old_parent}
          END IF;
          #{invalidate.("NEW")}
          RETURN NEW;
        END
        $$
        """

        {dep_fun, table, [body, trigger.(dep_fun, table, dep_fun)]}
      end

    up =
      [main, trigger.(fun, index.table, fun)] ++ Enum.flat_map(dependencies, &elem(&1, 2))

    signature = signature(up)

    down =
      Enum.flat_map(Enum.reverse(dependencies), fn {name, table, _} ->
        [
          "DROP TRIGGER IF EXISTS #{name} ON #{quote_ident(table)}",
          "DROP FUNCTION IF EXISTS #{name}()"
        ]
      end) ++
        [
          "DROP TRIGGER IF EXISTS #{fun} ON #{quote_ident(index.table)}",
          "DROP FUNCTION IF EXISTS #{fun}()",
          "DELETE FROM search_tracking WHERE resource = '#{key}'"
        ]

    record = """
    INSERT INTO search_tracking (resource, signature) VALUES ('#{key}', '#{signature}')
    ON CONFLICT (resource) DO UPDATE SET signature = EXCLUDED.signature, installed_at = clock_timestamp()
    """

    %{
      up: up ++ [record],
      down: down,
      signature: signature,
      triggers: [
        {fun, index.table} | Enum.map(dependencies, fn {name, table, _} -> {name, table} end)
      ]
    }
  end

  defp watches(schema, key, dep) do
    related = schema.__schema__(:association, dep.name).related
    column = &quote_ident(related.__schema__(:field_source, &1))
    fields = Enum.map(Enum.uniq(dep.fields ++ [dep.related_key]), column)
    fun = "goodbase_search_dep_#{key}_#{dep.name}"
    related_watch = {fun, dep.name, dep.table, column.(dep.related_key), fields}

    if dep.cardinality == :many_to_many do
      owner = quote_ident(dep.owner_column)
      join_fun = "goodbase_search_join_#{key}_#{dep.name}"

      unless byte_size(join_fun) <= 63 and join_fun =~ ~r/\A[a-z_][a-z0-9_]*\z/ do
        raise ArgumentError,
              "use short lowercase resource and association names for automatic tracking"
      end

      [
        related_watch,
        {join_fun, dep.membership, dep.join_table, owner,
         [owner, quote_ident(dep.related_column)]}
      ]
    else
      [related_watch]
    end
  end

  defp row(prefix, columns), do: Enum.map_join(columns, ", ", &"#{prefix}.#{&1}")

  defp signature(statements),
    do:
      :crypto.hash(:sha256, Enum.join(statements, "\n"))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 24)

  @doc "Validates and quotes a table or column identifier from a search schema."
  def quote_ident(name) do
    name = to_string(name)

    unless name =~ ~r/\A[a-zA-Z_][a-zA-Z0-9_]*\z/,
      do: raise(ArgumentError, "unsupported identifier #{inspect(name)}")

    ~s("#{name}")
  end

  @doc """
  Reports missing or outdated tracking, missing tables and async targets
  without PgFlow or a running drain. Returns `{:ok, warnings}` or
  `{:error, problems}`; never claims tracking is active without checking.
  """
  def check(modules \\ nil) do
    targets = if modules, do: Enum.map(modules, &Target.new!/1), else: Target.registered()

    tables =
      ~w(search_documents search_document_versions search_chunks search_tracking search_backfills search_sweeps search_dependency_epochs search_dependency_fanouts search_collection_originals)

    if Store.query!("SELECT 1 FROM unnest($1::text[]) name WHERE to_regclass(name) IS NULL", [
         tables
       ]).num_rows > 0 do
      {:error, [:missing_migrations]}
    else
      problems =
        Enum.flat_map(targets, &tracking_problems/1) ++
          Enum.flat_map(targets, &source_problems/1) ++
          for({:error, reason} <- [Catalog.check(), Vectors.check()], do: reason)

      indexes = ~w(search_documents_due search_document_versions_vector search_chunks_vector)

      recommendations =
        for [index] <-
              Store.query!(
                "SELECT name FROM unnest($1::text[]) name WHERE to_regclass(name) IS NULL",
                [indexes]
              ).rows,
            do: {:recommended_index, index}

      warnings = drain_warnings(targets) ++ recommendations

      if problems == [], do: {:ok, warnings}, else: {:error, problems ++ [warnings: warnings]}
    end
  end

  defp source_problems(%{kind: :collection}), do: []

  defp source_problems(%{schema: schema, index: index, key: key}) do
    related = for dep <- index.dependencies, do: schema.__schema__(:association, dep.name).related

    for module <- Enum.uniq([schema | related]),
        table = module.__schema__(:source),
        field <- missing_columns(module, table),
        do: {:missing_column, key, table, field}
  end

  defp missing_columns(module, table) do
    columns =
      Store.query!(
        """
        SELECT attname::text FROM pg_attribute
        WHERE attrelid = to_regclass($1) AND attnum > 0 AND NOT attisdropped
        """,
        [quote_ident(table)]
      ).rows

    expected =
      for field <- module.__schema__(:fields),
          do: to_string(module.__schema__(:field_source, field))

    expected -- List.flatten(columns)
  end

  defp drain_warnings(targets) do
    if Enum.any?(targets, &(&1.sync == :async)) do
      List.wrap(unless(GoodBase.PgFlow.enabled?(), do: :pgflow_unavailable)) ++
        List.wrap(unless(Drainer.running?(), do: :drain_not_running))
    else
      []
    end
  end

  defp tracking_problems(%{kind: :resource, index: %{track: :automatic}} = target) do
    sql = tracking_sql(target.module)

    installed =
      Store.query!("SELECT signature FROM search_tracking WHERE resource = $1", [target.key]).rows

    triggers =
      Enum.all?(sql.triggers, fn {name, table} ->
        Store.query!(
          "SELECT 1 FROM pg_trigger WHERE tgname = $1 AND tgrelid = to_regclass($2) AND NOT tgisinternal AND tgenabled IN ('O','A')",
          [name, ~s("#{table}")]
        ).num_rows == 1
      end)

    cond do
      installed == [] or not triggers -> [{:missing_tracking, target.key}]
      installed != [[sql.signature]] -> [{:outdated_tracking, target.key}]
      true -> []
    end
  end

  defp tracking_problems(_), do: []

  @doc "Counts identities by state, with the oldest due time and backfill checkpoint."
  def status(module, opts \\ []) do
    target = Target.new!(module)
    stats = Operations.counts(target, opts[:account_id])

    [[pending, expired, oldest]] =
      Store.query!(
        """
        SELECT count(*), count(*) FILTER (WHERE lease_expires_at <= now()), min(due_at)
        FROM search_dependency_fanouts WHERE resource = $1
        """,
        [target.key]
      ).rows

    backfill =
      case Store.query!(
             "SELECT cursor, requested, finished_at FROM search_backfills WHERE resource = $1",
             [target.key]
           ).rows do
        [[cursor, requested, finished]] ->
          %{cursor: cursor, requested: requested, finished_at: finished}

        [] ->
          nil
      end

    Map.merge(stats, %{
      scheduled: Scheduled.status(target),
      drain_running: Drainer.running?(),
      fanouts: %{pending: pending, expired: expired, oldest_due_at: oldest},
      backfill: backfill
    })
  end

  @doc "Advances one scheduled page, bypassing the wait between completed sweeps."
  def scheduled(module, opts \\ []) do
    Scheduled.advance(Target.new!(module), Keyword.get(opts, :batch_size, 100), 0)
  end

  @doc """
  Requests every source record in stable cursor order, checkpointing after
  each batch. An interrupted run resumes from its checkpoint; live writes are
  captured independently, so nothing is duplicated or lost. Options:
  `batch_size` (default 500), `max_batches` and `restart`.
  """
  def reindex(module, opts \\ []) do
    target = Target.new!(module)
    batch = Keyword.get(opts, :batch_size, 500)
    max_batches = Keyword.get(opts, :max_batches, :infinity)

    if batch not in 1..1000 or
         not (max_batches == :infinity or (is_integer(max_batches) and max_batches > 0)) do
      {:error, :invalid_batch}
    else
      [[started]] = Store.query!("SELECT clock_timestamp() AT TIME ZONE 'UTC'", []).rows
      backfill(target, Keyword.put(opts, :started, started), batch, max_batches, 0)
    end
  end

  defp checkpoint(target, opts, done) do
    Store.query!("SELECT pg_advisory_xact_lock(50705, hashtext($1))", [target.key])

    cursor =
      case Store.query!(
             "SELECT cursor, finished_at >= $2 FROM search_backfills WHERE resource = $1",
             [target.key, opts[:started]]
           ).rows do
        [[_, true]] -> Repo.rollback(:already_finished)
        [[cursor, nil]] -> if done == 0 and opts[:restart] == true, do: nil, else: cursor
        _ -> nil
      end

    if cursor == nil do
      Store.query!(
        """
        INSERT INTO search_backfills (resource, cursor, requested, started_at) VALUES ($1, NULL, 0, clock_timestamp())
        ON CONFLICT (resource) DO UPDATE SET cursor = NULL, requested = 0,
          started_at = clock_timestamp(), finished_at = NULL
        """,
        [target.key]
      )
    end

    cursor
  end

  defp backfill(target, _cursor, _batch, max, done) when max != :infinity and done >= max,
    do: {:ok, %{finished: false, batches: done, status: status(target.module)}}

  defp backfill(target, opts, batch, max, done) do
    case backfill_page(target, opts, batch, done) do
      {:ok, ^batch} ->
        backfill(target, opts, batch, max, done + 1)

      {:ok, _} ->
        {:ok, %{finished: true, batches: done + 1, status: status(target.module)}}

      {:error, :already_finished} ->
        {:ok, %{finished: true, batches: done, status: status(target.module)}}

      error ->
        error
    end
  end

  defp backfill_page(target, opts, batch, done) do
    Repo.transaction(fn ->
      cursor = checkpoint(target, opts, done)

      [[last, count]] =
        Store.query!(page_sql(target), [target.key, cursor, batch, target.sync == :manual]).rows

      if target.sync == :sync, do: publish_pending(target, Pipeline.settings())

      Store.query!(
        """
        UPDATE search_backfills SET cursor = coalesce($2, cursor), requested = requested + $3,
          finished_at = CASE WHEN $3 < $4 THEN clock_timestamp() END
        WHERE resource = $1
        """,
        [target.key, last, count, batch]
      )

      Operations.audit(opts, target.key, :reindexed, count)
      count
    end)
  end

  defp publish_pending(target, settings) do
    claims = Store.claim([target.key], settings.batch_size, settings.lease_seconds)

    Enum.each(claims, fn claim ->
      case Pipeline.process(target, claim, settings) do
        :published -> :ok
        error -> Repo.rollback(error)
      end
    end)

    if length(claims) == settings.batch_size, do: publish_pending(target, settings)
  end

  defp page_sql(%{kind: :collection}) do
    """
    WITH page AS (
      SELECT account_id, external_id, account_id::text || '/' || external_id AS position
      FROM search_collection_originals
      WHERE collection = $1 AND ($2::text IS NULL OR
        (account_id, external_id) > (split_part($2, '/', 1)::uuid, substr($2, 38)))
      ORDER BY account_id, external_id LIMIT $3 FOR SHARE
    ), requested AS (
      SELECT position, goodbase_search_request($1, account_id, external_id, false, $4) AS generation
      FROM page
    )
    SELECT (SELECT position FROM page ORDER BY account_id DESC, external_id DESC LIMIT 1),
      count(generation)::int FROM requested
    """
  end

  defp page_sql(%{schema: schema, pk: pk, index: index}) do
    pk_col = quote_ident(schema.__schema__(:field_source, pk))
    type = sql_type(schema, pk)

    account =
      if index.account,
        do: "#{quote_ident(schema.__schema__(:field_source, index.account))}::uuid",
        else: "NULL::uuid"

    """
    WITH page AS (
      SELECT #{pk_col} AS id, #{account} AS account FROM #{quote_ident(index.table)}
      WHERE $2::text IS NULL OR #{pk_col} > CAST($2::text AS #{type})
      ORDER BY #{pk_col} LIMIT $3 FOR SHARE
    ), requested AS (
      SELECT id, goodbase_search_request($1, account, id::text, false, $4) AS generation FROM page
    )
    SELECT (SELECT id::text FROM page ORDER BY page.id DESC LIMIT 1), count(generation)::int FROM requested
    """
  end

  @doc "Returns the PostgreSQL type used for an indexing cursor."
  def sql_type(schema, field) do
    case schema.__schema__(:type, field) do
      type when type in [:id, :integer] -> "bigint"
      type when type in [:binary_id, Ecto.UUID] -> "uuid"
      :string -> "text"
      other -> raise ArgumentError, "unsupported key type #{inspect(other)}"
    end
  end

  @doc """
  Repairs one batch of missing, orphaned and definition-stale documents.
  Reports exhausted failures separately; only explicit retry resets their budget.
  """
  def reconcile(module, opts \\ []), do: repair(module, :reconciled, opts)

  @doc "Gives one bounded batch of failed identities another attempt budget."
  def retry(module, opts \\ []), do: repair(module, :retried, opts)

  defp repair(module, action, opts) do
    target = Target.new!(module)
    batch = Keyword.get(opts, :batch_size, 100)

    if batch in 1..1000,
      do: repair_page(target, action, batch, opts),
      else: {:error, :invalid_batch}
  end

  defp repair_page(target, action, batch, opts) do
    Repo.transaction(fn ->
      Store.query!("SELECT pg_advisory_xact_lock(50705, hashtext($1))", [target.key])
      counts = request_repairs(target, action, batch)
      if target.sync == :sync, do: publish_pending(target, Pipeline.settings())
      Operations.audit(opts, target.key, action, counts.requested)
      if action == :retried, do: Metrics.retry(target.key, counts.requested)
      Map.merge(counts, %{resource: target.key, batch_full: counts.requested == batch})
    end)
  end

  defp request_repairs(target, action, batch) do
    held = target.sync == :manual
    {source, id, account} = source_sql(target)
    live = "SELECT #{id} AS id, #{account} AS account FROM #{source}"

    [[failed]] =
      Store.query!(
        "SELECT count(*) FROM search_documents WHERE resource = $1 AND status = 'failed'",
        [target.key]
      ).rows

    [[missing, stale]] =
      Store.query!(
        """
        WITH candidates AS MATERIALIZED (
          SELECT s.*, v.id IS NULL AS missing FROM (#{live}) s
          LEFT JOIN search_documents d ON d.resource = $1 AND d.source_id = s.id
            AND d.account_id IS NOT DISTINCT FROM s.account
          LEFT JOIN search_document_versions v ON v.id = d.active_version_id
          WHERE NOT $5 AND (d.id IS NULL OR (d.requested_generation = d.satisfied_generation
            AND (v.id IS NULL OR v.definition_version <> $2)))
          ORDER BY s.account, s.id LIMIT $3 FOR SHARE OF s SKIP LOCKED
        ), requested AS (
          SELECT missing, goodbase_search_request($1, account, id, false, $4) FROM candidates
        ) SELECT count(*) FILTER (WHERE missing), count(*) FILTER (WHERE NOT missing) FROM requested
        """,
        [target.key, target.definition_version, batch, held, action == :retried]
      ).rows

    changed =
      Store.query!(
        """
        WITH candidates AS MATERIALIZED (
          SELECT d.* FROM search_documents d WHERE d.resource = $1 AND
            (($4 AND status = 'failed') OR (NOT $4 AND NOT deleted AND status <> 'failed'
            AND NOT EXISTS (SELECT 1 FROM (#{live}) s WHERE s.id = d.source_id
              AND s.account IS NOT DISTINCT FROM d.account_id)))
          ORDER BY d.id LIMIT $2 FOR UPDATE SKIP LOCKED
        ) SELECT goodbase_search_request($1, account_id, source_id, deleted OR NOT EXISTS (
            SELECT 1 FROM (#{live}) s WHERE s.id = d.source_id AND s.account IS NOT DISTINCT FROM d.account_id), $3)
          FROM candidates d
        """,
        [target.key, batch - missing - stale, held, action == :retried]
      ).num_rows

    %{
      missing: missing,
      orphaned: if(action == :reconciled, do: changed, else: 0),
      failed: failed,
      definition_stale: stale,
      requested: missing + stale + changed
    }
  end

  defp source_sql(%{kind: :collection, key: key}) do
    {"search_collection_originals WHERE collection = '#{key}'", "external_id", "account_id"}
  end

  defp source_sql(%{schema: schema, pk: pk, index: index}) do
    account =
      if index.account,
        do: "#{quote_ident(schema.__schema__(:field_source, index.account))}::uuid",
        else: "NULL::uuid"

    {quote_ident(index.table), "#{quote_ident(schema.__schema__(:field_source, pk))}::text",
     account}
  end

  @doc """
  Lists collection documents deleted after `since`, as `{account_id, id}`.
  Read them from the database that saw the deletions (the damaged primary or
  a replica) before restoring originals from an older backup. Tombstones are
  derived rows, so products that may lose them too should keep their own
  deletion log in the same shape.
  """
  def deleted_since(module, %DateTime{} = since) do
    target = collection!(module)

    Store.query!(
      """
      SELECT account_id::text, source_id FROM search_documents
      WHERE resource = $1 AND deleted AND updated_at > $2 ORDER BY updated_at, id
      """,
      [target.key, since]
    ).rows
    |> Enum.map(&List.to_tuple/1)
  end

  @doc """
  Applies deletions to restored originals before the collection is served,
  and records index deletions. Returns how many originals it removed.
  """
  def replay_deletions(module, entries) do
    target = collection!(module)

    Repo.transact(fn ->
      removed =
        Enum.count(entries, fn {account, id} ->
          %{num_rows: count} =
            Store.query!(
              """
              DELETE FROM search_collection_originals
              WHERE account_id = $1::text::uuid AND collection = $2 AND external_id = $3
              """,
              [account, target.key, id]
            )

          Store.request(target.key, account, id, true, false)
          count == 1
        end)

      Operations.audit([], target.key, :deletions_replayed, removed)
      {:ok, removed}
    end)
  end

  defp collection!(module) do
    case Target.new!(module) do
      %{kind: :collection} = target -> target
      _ -> raise ArgumentError, "#{inspect(module)} is not a collection"
    end
  end

  @doc """
  Detaches derived versions and passages for a target and requests a full
  rebuild from the source. Collection originals are never touched.
  """
  def rebuild(module, opts \\ []) do
    target = Target.new!(module)

    Repo.transaction(fn ->
      Store.query!(
        """
        UPDATE search_documents SET active_version_id = NULL WHERE resource = $1
        """,
        [target.key]
      )

      Operations.audit(opts, target.key, :detached, 1)
    end)

    reindex(module, Keyword.put(opts, :restart, true))
  end
end
