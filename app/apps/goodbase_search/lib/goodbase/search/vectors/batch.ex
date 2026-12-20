defmodule GoodBase.Search.Vectors.Batch do
  @moduledoc """
  Fills missing vectors for one verified model. Workers lock chunks, not the
  serving pointer. Only isolated input failures consume the per-chunk budget;
  exhausted chunks remain missing for status, activation and rollback.
  """
  import GoodBase.Search.Indexing.Store, only: [query!: 2]
  alias GoodBase.{Authorization, Repo}
  alias GoodBase.Search.Indexing.Target
  alias GoodBase.Search.Vectors.{Authority, Manifest, Model, Paid, SpendAdapter}

  @max_attempts 3

  @sources """
  FROM unnest($2::text[], $3::text[], $4::boolean[]) AS t(resource,definition,collection)
  JOIN search_documents d ON d.resource=t.resource
  LEFT JOIN search_document_versions v ON v.id=d.active_version_id
  """
  @fresh """
  d.requested_generation=d.satisfied_generation AND
  (d.deleted OR (v.retrievable AND v.definition_version=t.definition AND NOT EXISTS (
    SELECT 1 FROM jsonb_each_text(v.dependencies) dep
    LEFT JOIN search_dependency_epochs x ON x.key=dep.key
    WHERE coalesce(x.epoch,0) <> dep.value::bigint)))
  """
  @chunks """
  #{@sources}
  JOIN search_chunks c ON c.version_id=v.id
  LEFT JOIN search_embeddings e ON e.chunk_id=c.id AND e.model_id=$1
  LEFT JOIN search_embedding_failures f ON f.chunk_id=c.id AND f.model_id=$1
  WHERE NOT d.deleted AND (#{@fresh})
  """

  defp params(id, external) do
    targets =
      Enum.filter(
        Target.registered(),
        &(&1.embeddings and (not external or &1.external_embedding))
      )

    [
      id,
      Enum.map(targets, & &1.key),
      Enum.map(targets, & &1.definition_version),
      Enum.map(targets, &(&1.kind == :collection))
    ]
  end

  @doc "Counts eligible chunks, stored vectors and missing chunks awaiting operator retry."
  def counts(id, external) do
    [[embedded, total, failed]] =
      query!(
        """
        SELECT count(e.chunk_id),count(*),
          count(*) FILTER (WHERE e.chunk_id IS NULL AND f.attempts=#{@max_attempts}) #{@chunks}
        """,
        params(id, external)
      ).rows

    %{embedded: embedded, total: total, failed: failed}
  end

  @doc """
  Releases exhausted chunks for one model after the cause is fixed. Returns
  the number released. Resume with `Vectors.reembed/2` or `Vectors.rollback/2`.
  """
  def retry_failed(id) do
    query!(
      "DELETE FROM search_embedding_failures WHERE model_id=$1 AND attempts=#{@max_attempts}",
      [id]
    ).num_rows
  end

  @doc "Rejects incomplete coverage, pending generations and stale dependency epochs."
  def ready?(m) do
    args = params(m.id, m.external)

    [[ready]] =
      query!(
        """
        SELECT NOT EXISTS (SELECT 1 #{@sources} WHERE (#{@fresh}) IS NOT TRUE)
           AND NOT EXISTS (SELECT 1 #{@chunks} AND e.chunk_id IS NULL)
        """,
        args
      ).rows

    ready
  end

  @doc "Runs one lifecycle batch and returns the number of rows claimed, including rejects."
  def run(m, limit, purpose \\ "reembed") do
    with {:ok, result} <- drain(m, limit, purpose), do: {:ok, result.claimed}
  end

  @doc """
  Claims up to `limit` unlocked chunks. A full batch or `retry?` warrants
  continuation. Provider-wide errors roll back and must be retried with backoff.
  """
  def drain(m, limit, purpose \\ "index")

  def drain(%{billing: {:spending, _}} = m, limit, purpose)
      when limit in 1..512 and purpose in ["index", "reembed", "rollback"],
      do: paid(m, limit, purpose)

  def drain(m, limit, _) when limit in 1..512 do
    Repo.transact(
      fn ->
        rows =
          query!(
            """
            SELECT c.id,d.account_id,CASE WHEN t.collection THEN v.title END,c.section,c.text #{@chunks}
            AND e.chunk_id IS NULL AND coalesce(f.attempts,0) < #{@max_attempts}
            ORDER BY c.id LIMIT $5 FOR NO KEY UPDATE OF c SKIP LOCKED
            """,
            params(m.id, m.external) ++ [limit]
          ).rows

        if Enum.any?(rows, &blocked?(m, &1)),
          do: {:error, :spending_denied},
          else: generate(m, rows)
      end,
      timeout: 120_000
    )
  end

  def drain(_, _, _), do: {:error, :invalid_limit}

  defp blocked?(m, [_, id | _]), do: Paid.blocked?(m, id && Ecto.UUID.load!(id))

  defp paid(m, limit, purpose) do
    with {:ok, %Manifest{} = b} <- Repo.transact(fn -> claim(m, limit, purpose) end) do
      case reload(m, b) do
        {:ok, rows} -> publish(m, b, rows, Paid.execute(b, Enum.map(rows, &elem(&1, 2)), nil))
        {:error, :stale} -> stale(b)
      end
    else
      {:ok, {:idle, due}} -> idle(due)
      {:ok, :deferred} -> result(0, true)
      error -> error
    end
  end

  defp idle(due) do
    {:ok, batch} = result(0, false)
    {:ok, Map.put(batch, :wake_at, due)}
  end

  # Include cooldowns that expired while this claim was waiting for a lock.
  defp wake_at(model, purpose) do
    [[due]] =
      query!(
        """
        SELECT least(
          (SELECT min(lease_until) FROM paid_embedding_batches
           WHERE model_id=$1 AND purpose=$2 AND state='leased'),
          (SELECT min(retry_after) FROM paid_embedding_cooldowns
           WHERE model_id=$1 AND retry_after > transaction_timestamp()))
        """,
        [model, purpose]
      ).rows

    due
  end

  defp result(n, retry?), do: {:ok, %{claimed: n, embedded: n, retry?: retry?, rejected?: false}}

  defp claim(m, limit, purpose) do
    case Manifest.resume(m.id, purpose) do
      nil -> claim_new(m, limit, purpose)
      batch -> {:ok, batch}
    end
  end

  @eligible """
    SELECT c.id,c.version_id,d.account_id::text,CASE WHEN t.collection THEN v.title END,c.section,c.text #{@chunks}
    AND ($5::bigint IS NULL OR octet_length(normalize(concat_ws(chr(10),
        CASE WHEN t.collection THEN v.title END,c.section,c.text), NFC)) <= $5)
    AND e.chunk_id IS NULL AND NOT EXISTS (
      SELECT 1 FROM paid_embedding_items i WHERE i.model_id=$1 AND i.active AND i.chunk_id=c.id)
    AND NOT EXISTS (SELECT 1 FROM paid_embedding_cooldowns k WHERE k.model_id=$1
      AND k.payer_key=coalesce(d.account_id::text,'sponsor') AND k.retry_after>clock_timestamp())
  """

  defp claim_new(m, limit, purpose) do
    bounds = SpendAdapter.batch_limits(m)
    args = params(m.id, m.external) ++ [bounds && bounds.bytes]

    case query!(@eligible <> " ORDER BY c.id LIMIT 1 FOR NO KEY UPDATE OF c SKIP LOCKED", args).rows do
      [] ->
        {:ok, {:idle, wake_at(m.id, purpose)}}

      [[_, _, owner | _]] ->
        case claim_payer(m, purpose, owner, args, limit, bounds) do
          {:error, :spending_denied} ->
            cooldown(m.id, owner || "sponsor", nil)
            {:ok, :deferred}

          result ->
            result
        end
    end
  end

  defp claim_payer(_, _, _, _, _, nil), do: {:error, :spending_denied}

  defp claim_payer(m, purpose, owner, args, limit, bounds) do
    rows =
      query!(
        @eligible <>
          " AND d.account_id IS NOT DISTINCT FROM $6::text::uuid ORDER BY c.id LIMIT $7 FOR NO KEY UPDATE OF c SKIP LOCKED",
        args ++ [owner, min(limit, bounds.count)]
      ).rows

    items =
      Enum.reduce_while(rows, {[], bounds.bytes}, fn row, {items, remaining} ->
        {_, _, input} = entry = item(row)
        left = remaining - byte_size(input)
        if left < 0, do: {:halt, {items, remaining}}, else: {:cont, {[entry | items], left}}
      end)

    case items do
      {[], _} -> {:error, :spending_denied}
      {selected, _} -> persist(m, purpose, owner, Enum.reverse(selected))
    end
  end

  defp item([id, version, owner | parts]),
    do: {id, version, elem(input_key([id, owner | parts]), 1)}

  defp persist(m, purpose, owner, items) do
    with {:ok, grant} <- Authority.grant(m, owner),
         {:ok, b} <-
           Paid.create(
             m,
             grant,
             owner,
             purpose,
             Enum.map(items, &elem(&1, 2)),
             owner || "sponsor",
             nil
           ) do
      for {{id, v, text}, ordinal} <- Enum.with_index(items) do
        query!(
          "INSERT INTO paid_embedding_items(batch_id,ordinal,model_id,chunk_id,version_id,input_digest) VALUES ($1::text::uuid,$2,$3,$4,$5,$6)",
          [b.id, ordinal, m.id, id, v, Manifest.digest(text)]
        )
      end

      {:ok, b}
    end
  end

  @doc "Reloads the exact active chunks with fresh permissions and dependencies."
  def reload(m, b) do
    rows =
      query!(
        """
        SELECT c.id,c.version_id,d.account_id::text,CASE WHEN t.collection THEN v.title END,c.section,c.text #{@chunks}
        AND d.account_id IS NOT DISTINCT FROM $5::text::uuid
        AND EXISTS (SELECT 1 FROM paid_embedding_items i WHERE i.batch_id=$6::text::uuid AND i.active
          AND i.chunk_id=c.id AND i.version_id=c.version_id AND i.model_id=$1)
        ORDER BY c.id
        """,
        params(m.id, m.external) ++ [b.constraints["owner"], b.id]
      ).rows

    items = Enum.map(rows, &item/1)

    if Manifest.digest(Enum.map(items, &elem(&1, 2))) == b.manifest_digest,
      do: {:ok, items},
      else: {:error, :stale}
  end

  defp publish(m, b, rows, {:ok, vectors}) do
    with {:ok, fresh} <- Authority.scope(b),
         {:ok, _} = result <-
           Authorization.permission_transaction(fresh, "search:paid_embed", fn _ ->
             commit_vectors(m, b, rows, vectors)
           end) do
      result
    else
      _ -> quarantine(b)
    end
  end

  defp publish(_, b, _, {:denied, reset}) do
    Repo.transact(fn ->
      if Manifest.finish(b, "denied") do
        release(b)

        cooldown(b.model_id, b.payer_key, reset)
      end

      result(0, true)
    end)
  end

  defp publish(_, b, _, _), do: quarantine(b)

  defp cooldown(model_id, payer_key, reset) do
    query!(
      """
      INSERT INTO paid_embedding_cooldowns(model_id,payer_key,retry_after)
      VALUES ($1,$2,least($3::timestamptz,clock_timestamp()+interval '5 minutes'))
      ON CONFLICT (model_id,payer_key) DO UPDATE SET retry_after=excluded.retry_after
      """,
      [model_id, payer_key, reset]
    )
  end

  defp commit_vectors(m, b, rows, vectors) do
    query!("SELECT id FROM search_embedding_models WHERE id=$1 FOR SHARE", [m.id])

    with true <- Manifest.current?(b),
         {:ok, ^rows} <- reload(m, b),
         true <- Manifest.finish(b, "complete") do
      store_vectors(m, rows, vectors)
      release(b)
      result(length(rows), true)
    else
      _ -> {:error, :stale}
    end
  end

  defp store_vectors(m, rows, vectors) do
    args = params(m.id, m.external)

    for {{id, version, _}, vector} <- Enum.zip(rows, vectors) do
      result =
        query!(
          """
          INSERT INTO search_embeddings(model_id,chunk_id,embedding)
          SELECT $1,c.id,$5 #{@chunks} AND c.id=$6 AND c.version_id=$7
          FOR SHARE OF d,c ON CONFLICT DO NOTHING
          """,
          args ++ [vector, id, version]
        )

      if result.num_rows != 1, do: Repo.rollback(:stale)
    end
  end

  defp stale(b) do
    if Manifest.releasable?(b),
      do: Repo.transact(fn -> release_stale(b) end),
      else: quarantine(b)
  end

  defp release_stale(b) do
    if Manifest.finish(b, "denied"), do: release(b)
    result(0, true)
  end

  defp quarantine(b) do
    Manifest.finish(b, "quarantined")
    {:error, :spending_denied}
  end

  defp release(b),
    do:
      query!("UPDATE paid_embedding_items SET active=false WHERE batch_id=$1::text::uuid", [b.id])

  defp generate(m, rows) do
    groups = Enum.group_by(rows, &input_key/1, &hd/1) |> Map.to_list()
    result = %{claimed: length(rows), embedded: 0, retry?: false, rejected?: false}

    case embed(m, groups, result) do
      {:error, _} = error ->
        # A provider error doesn't identify bad inputs. Don't charge any
        # chunk if even the same fixed probe used at activation fails.
        case Model.generate(m, ["configuration check"], :document) do
          {:ok, _} -> {:ok, isolate(m, groups, result)}
          _ -> error
        end

      success ->
        success
    end
  end

  defp input_key([id, account, title, section, text]) do
    input =
      [title, section, text]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")
      |> String.normalize(:nfc)

    {account || id, input}
  end

  defp embed(_, [], result), do: {:ok, result}

  defp embed(m, groups, result) do
    texts = for {{_, text}, _} <- groups, do: text

    with {:ok, vectors} <- Model.generate(m, texts, :document) do
      inserted =
        for {{_, ids}, vector} <- Enum.zip(groups, vectors) do
          query!(
            """
            INSERT INTO search_embeddings(model_id,chunk_id,embedding)
            SELECT $1,c.id,$2 FROM search_chunks c JOIN search_documents d ON d.active_version_id=c.version_id
            WHERE c.id=ANY($3::bigint[]) AND NOT d.deleted AND d.requested_generation=d.satisfied_generation
            ON CONFLICT DO NOTHING
            """,
            [m.id, vector, ids]
          ).num_rows
        end

      ids = Enum.flat_map(groups, &elem(&1, 1))

      query!(
        "DELETE FROM search_embedding_failures WHERE model_id=$1 AND chunk_id=ANY($2::bigint[])",
        [m.id, ids]
      )

      {:ok, %{result | embedded: result.embedded + Enum.sum(inserted)}}
    end
  end

  defp isolate(m, [{_, ids}], result) do
    attempts =
      query!(
        """
        INSERT INTO search_embedding_failures(model_id,chunk_id,attempts)
        SELECT $1,unnest($2::bigint[]),1
        ON CONFLICT (model_id,chunk_id) DO UPDATE
        SET attempts=least(search_embedding_failures.attempts+1,#{@max_attempts}) RETURNING attempts
        """,
        [m.id, ids]
      ).rows

    %{result | rejected?: true, retry?: Enum.any?(attempts, fn [n] -> n < @max_attempts end)}
  end

  # Follow only one failing branch per batch to bound provider calls to
  # two per split level even when every document is rejected.
  defp isolate(m, groups, result) do
    {left, right} = Enum.split(groups, div(length(groups), 2))

    Enum.reduce([left, right], result, fn half, acc ->
      case embed(m, half, acc) do
        {:ok, next} -> next
        {:error, _} when acc.rejected? -> %{acc | retry?: true}
        {:error, _} -> isolate(m, half, acc)
      end
    end)
  end

  @doc "Removes obsolete vectors against the current snapshot even if journal entries are missing."
  def remove_retired(id, limit) do
    query!(
      """
      DELETE FROM search_embeddings WHERE model_id=$1 AND chunk_id IN (
        SELECT e.chunk_id FROM search_embeddings e JOIN search_chunks c ON c.id=e.chunk_id
        WHERE e.model_id=$1 AND NOT EXISTS (
          SELECT 1 FROM search_documents d WHERE d.active_version_id=c.version_id AND NOT d.deleted)
        ORDER BY e.chunk_id LIMIT $2)
      """,
      [id, limit]
    ).num_rows
  end
end
