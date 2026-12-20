defmodule GoodBase.Search.Operations do
  @moduledoc "Installation-wide search operations for trusted release operators and superadmins."
  import Ecto.Query
  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.{Audit, Repo}
  alias GoodBase.Search.Indexing.{Store, Target}
  alias GoodBase.Search.{Maintenance, Metrics, Vectors}

  @doc "Runs one confirmed batch, checking authority in the transaction that changes the index."
  def repair(scope, key, action) do
    Repo.transact(fn ->
      with true <- authorized?(scope),
           %Target{module: module} <- Enum.find(Target.registered(), &(&1.key == key)),
           true <- action in [:reindex, :reconcile, :retry] do
        opts = [batch_size: 100, actor: scope]

        repair_batch(action, module, opts)
      else
        _ -> {:error, :unauthorized}
      end
    end)
  end

  defp repair_batch(:reindex, module, opts),
    do: Maintenance.reindex(module, [max_batches: 1] ++ opts)

  defp repair_batch(:reconcile, module, opts), do: Maintenance.reconcile(module, opts)
  defp repair_batch(:retry, module, opts), do: Maintenance.retry(module, opts)

  @doc "Rechecks the superadmin flag and holds it stable during a repair transaction."
  def authorized?(%Scope{user: %User{id: id}, impersonator: nil} = scope) do
    Scope.superadmin?(scope) and
      Repo.one(from u in User, where: u.id == ^id, select: u.superadmin, lock: "FOR SHARE") ==
        true
  end

  def authorized?(_), do: false

  @doc "Records the operator and count without copying source data into the audit log."
  def audit(opts, key, action, count) do
    Audit.log(Keyword.get(opts, :actor, {:system, "search"}), "search.#{action}", {"search", key},
      metadata: %{"count" => count}
    )
  end

  @doc "Reports vector storage even when providers are disabled. Never calls a provider."
  defdelegate vectors(), to: Vectors, as: :status

  @doc "Runs one explicit model operation. Activation requires evaluation and a rollback window."
  def model(action, id, opts \\ [])

  def model(:cancel, id, _) do
    audit([], id, "cancel_requested", 1)
    Vectors.cancel(id)
  end

  def model(action, id, opts) when action in [:stage, :reembed, :activate, :rollback] do
    with n when n > 0 <- map_size(Vectors.Model.configured()),
         true <-
           action != :activate or
             (opts[:evaluated] == true and is_integer(opts[:rollback_seconds]) and
                opts[:rollback_seconds] > 0) do
      args = if action == :stage, do: [id], else: [id, opts]
      audit([], id, "#{action}_requested", 1)
      apply(Vectors, action, args)
    else
      false -> {:error, :evaluation_and_rollback_window_required}
      _ -> {:error, :vectors_disabled}
    end
  end

  @doc "Previews retired versions, or expired embeddings and history with vectors: true. Only delete: true removes rows."
  def prune(module, opts \\ []) do
    target = Target.new!(module)
    policy = Application.get_env(:goodbase_search, :retention, [])
    batch = Keyword.get(opts, :batch_size, 100)

    with {:ok, _} <- Keyword.validate(opts, [:batch_size, :vectors, :delete, :actor]),
         seconds when is_integer(seconds) and seconds > 0 <- policy[:seconds],
         protected when is_list(protected) <- policy[:protected_versions],
         true <- Enum.all?(protected, &(is_integer(&1) and &1 > 0)),
         true <- batch in 1..1000,
         true <- is_boolean(Keyword.get(opts, :vectors, false)),
         true <- is_boolean(Keyword.get(opts, :delete, false)) do
      Repo.transact(fn -> prune_batch(target.key, seconds, protected, batch, opts) end)
    else
      _ -> {:error, :invalid_retention_or_batch}
    end
  end

  defp prune_batch(key, seconds, protected, batch, opts) do
    cond do
      Vectors.protected?() -> {:error, :rollback_protected}
      opts[:vectors] -> prune_vectors(key, seconds, protected, batch, opts)
      true -> prune_settled_versions(key, seconds, protected, batch, opts[:delete] == true)
    end
  end

  defp prune_vectors(key, seconds, protected, batch, opts) do
    [[installed]] =
      Store.query!(
        """
        SELECT to_regclass('search_embedding_models') IS NOT NULL AND to_regclass('search_embeddings') IS NOT NULL
          AND EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid=to_regclass('search_embedding_changes')
            AND attname='recorded_at' AND NOT attisdropped)
        """,
        []
      ).rows

    unless installed, do: Repo.rollback(:not_installed)

    embeddings =
      Store.query!(
        """
        SELECT e.model_id,e.chunk_id,pg_column_size(e) FROM search_embeddings e
        JOIN search_embedding_models m ON m.id=e.model_id
        JOIN search_chunks c ON c.id=e.chunk_id
        JOIN search_document_versions v ON v.id=c.version_id
        JOIN search_documents d ON d.id=v.document_id
        WHERE d.resource=$1 AND m.state='retired'
          AND m.protected_until < statement_timestamp() - $3::bigint * interval '1 second'
          AND NOT (v.id=ANY($2::bigint[])) AND d.requested_generation=d.satisfied_generation
          AND d.lease_token IS NULL AND v.generation <= d.satisfied_generation
        ORDER BY e.model_id,e.chunk_id LIMIT $4 FOR UPDATE OF d,c,e SKIP LOCKED
        """,
        [key, protected, seconds, batch]
      ).rows

    changes =
      Store.query!(
        """
        SELECT j.id,pg_column_size(j) FROM search_embedding_changes j
        WHERE j.resource=$1 AND j.recorded_at < statement_timestamp() - $3::bigint * interval '1 second'
          AND j.id < (SELECT max(id) FROM search_embedding_changes WHERE resource=$1)
          AND NOT EXISTS (SELECT 1 FROM search_embedding_models m WHERE m.state <> 'retired' AND m.checkpoint=j.id)
          AND NOT (coalesce(j.old_version,0)=ANY($2::bigint[]) OR coalesce(j.new_version,0)=ANY($2::bigint[]))
        ORDER BY j.recorded_at,j.id LIMIT $4 FOR UPDATE SKIP LOCKED
        """,
        [key, protected, seconds, batch - length(embeddings)]
      ).rows

    pairs = for [model, chunk, _] <- embeddings, do: {model, chunk}
    ids = Enum.map(changes, &hd/1)
    delete? = opts[:delete] == true

    # The lifecycle lock excludes other pruners and model switches. Appends during
    # selection cannot make a candidate newer than the journal head we retained.
    case Vectors.Lifecycle.try_lock_journal_writers([key]) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end

    deleted =
      if delete? do
        {models, chunks} = Enum.unzip(pairs)

        vectors =
          Store.query!(
            """
            DELETE FROM search_embeddings e USING unnest($1::text[],$2::bigint[]) AS x(model,chunk)
            WHERE e.model_id=x.model AND e.chunk_id=x.chunk
            """,
            [models, chunks]
          ).num_rows

        count =
          vectors +
            Store.query!("DELETE FROM search_embedding_changes WHERE id=ANY($1)", [ids]).num_rows

        audit(opts, key, :vectors_pruned, count)
        count
      else
        0
      end

    {:ok,
     %{
       resource: key,
       preview: not delete?,
       embeddings: pairs,
       changes: ids,
       deleted: deleted,
       estimated_bytes: Enum.sum(Enum.map(embeddings ++ changes, &List.last/1))
     }}
  end

  defp prune_settled_versions(key, seconds, protected, batch, delete?) do
    rows =
      Store.query!(
        """
        SELECT v.id, pg_column_size(v),
          (SELECT count(*) FROM search_chunks c WHERE c.version_id = v.id),
          (SELECT coalesce(sum(pg_column_size(c)),0) FROM search_chunks c WHERE c.version_id = v.id)
        FROM search_documents d JOIN search_document_versions v ON v.document_id = d.id
        WHERE d.resource = $1 AND d.active_version_id IS DISTINCT FROM v.id
          AND d.requested_generation = d.satisfied_generation AND d.lease_token IS NULL
          AND v.generation <= d.satisfied_generation AND NOT (v.id = ANY($2::bigint[]))
          AND d.published_at < statement_timestamp() - $3::bigint * interval '1 second'
          AND v.inserted_at < statement_timestamp() - $3::bigint * interval '1 second'
        ORDER BY v.id LIMIT $4 FOR UPDATE OF d, v SKIP LOCKED
        """,
        [key, protected, seconds, batch]
      ).rows

    ids = Enum.map(rows, &hd/1)

    deleted =
      if delete? do
        count =
          Store.query!("DELETE FROM search_document_versions WHERE id = ANY($1)", [ids]).num_rows

        audit([], key, :pruned, count)
        count
      else
        0
      end

    {:ok,
     %{
       resource: key,
       preview: not delete?,
       versions: ids,
       deleted: deleted,
       chunks: Enum.sum(for [_, _, n, _] <- rows, do: n),
       estimated_bytes: Enum.sum(for [_, v, _, c] <- rows, do: v + c)
     }}
  end

  @doc "Returns a database-only snapshot for the operator dashboard."
  def status do
    [[storage]] =
      Store.query!(
        """
        SELECT pg_total_relation_size('search_documents') +
               pg_total_relation_size('search_document_versions') +
               pg_total_relation_size('search_chunks')
        """,
        []
      ).rows

    :telemetry.execute([:goodbase, :search, :storage, :stop], %{bytes: storage}, %{})

    %{
      index_bytes: storage,
      resources: Enum.map(Target.registered(), &Maintenance.status(&1.module)),
      vectors: vectors()
    }
  end

  @doc "Counts indexed identities and active passages, optionally for one account."
  def counts(target, account) do
    result =
      Store.query!(
        """
        SELECT count(*) FILTER (WHERE status = 'ready' AND v.id IS NOT NULL AND requested_generation = satisfied_generation) AS ready,
          count(*) FILTER (WHERE requested_generation > satisfied_generation AND NOT held AND status <> 'failed') AS pending,
          count(*) FILTER (WHERE held) AS held, count(*) FILTER (WHERE status = 'failed') AS failed,
          count(*) FILTER (WHERE deleted) AS deleted, count(*) FILTER (WHERE NOT deleted) AS documents,
          count(*) FILTER (WHERE lease_expires_at > now()) AS leased,
          count(*) FILTER (WHERE lease_expires_at <= now()) AS expired,
          min(due_at) FILTER (WHERE NOT held) AS oldest_due_at,
          extract(epoch FROM now() - min(updated_at) FILTER (WHERE status = 'pending'))::bigint AS pending_seconds,
          max(published_at) AS last_published_at, max(requested_generation) AS requested_generation,
          max(v.generation) AS active_generation,
          coalesce(sum((SELECT count(*) FROM search_chunks c WHERE c.version_id = v.id)),0)::bigint AS chunks,
          coalesce(sum(pg_column_size(v)),0)::bigint AS active_bytes
        FROM search_documents d LEFT JOIN search_document_versions v ON v.id = d.active_version_id
        WHERE resource = $1 AND ($2::text IS NULL OR account_id = $2::text::uuid)
        """,
        [target.key, account]
      )

    stats =
      Map.new(
        Enum.zip(
          ~w(ready pending held failed deleted documents leased expired oldest_due_at pending_seconds last_published_at requested_generation active_generation chunks active_bytes)a,
          hd(result.rows)
        )
      )

    coverage = if stats.documents > 0, do: stats.ready / stats.documents
    Metrics.status(target.key, stats, coverage, account)

    Map.merge(stats, %{
      coverage: coverage,
      account_id: account,
      resource: target.key,
      sync: target.sync
    })
  end
end
