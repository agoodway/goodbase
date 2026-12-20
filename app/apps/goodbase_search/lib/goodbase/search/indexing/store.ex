defmodule GoodBase.Search.Indexing.Store do
  @moduledoc """
  SQL for durable pending work, leases and atomic publication. Queries bind
  identities and document text, so none of them are logged.
  """
  alias GoodBase.Repo

  @doc false
  # Only static SQL and quoted schema identifiers; caller values are bound parameters.
  # sobelow_skip ["SQL.Query"]
  def query!(sql, params), do: Repo.query!(sql, params, log: false)

  @doc "Records a new generation for an identity and returns it."
  def request(key, account, source_id, deleted?, held?) do
    %{rows: [[generation]]} =
      query!("SELECT goodbase_search_request($1, $2::text::uuid, $3, $4, $5)", [
        key,
        account,
        source_id,
        deleted?,
        held?
      ])

    generation
  end

  @doc "Tombstones other live identities of the same source after an account move."
  def retire_moved(key, account, source_id, mode) do
    %{rows: retired} =
      query!(
        """
        SELECT id, goodbase_search_request(resource, account_id, source_id, true, $4)
        FROM search_documents
        WHERE resource = $1 AND source_id = $2
          AND account_id IS DISTINCT FROM $3::text::uuid AND NOT deleted
        """,
        [key, source_id, account, mode == :held]
      )

    if mode == :sync do
      for [id, generation] <- retired do
        :published = publish(%{id: id, generation: generation, token: nil}, :deleted)
      end
    end

    :ok
  end

  @doc "Reads the current identity row, or nil."
  def document(key, account, source_id) do
    case query!(
           """
           SELECT id, requested_generation, satisfied_generation, deleted
           FROM search_documents
           WHERE resource = $1 AND account_id IS NOT DISTINCT FROM $2::text::uuid AND source_id = $3
           """,
           [key, account, source_id]
         ).rows do
      [[id, requested, satisfied, deleted]] ->
        %{id: id, requested: requested, satisfied: satisfied, deleted: deleted}

      [] ->
        nil
    end
  end

  @claim_columns """
  d.id, d.resource, d.account_id::text, d.source_id, d.lease_token::text, d.lease_generation
  """

  @doc """
  Claims a bounded batch of due identities in one short transaction. Each claim
  carries a unique lease token, the claimed generation and an expiry, after
  which another worker may reclaim it. A newer generation may be claimed
  during an older lease; the replaced token can then neither publish nor
  clear the newer work.
  """
  def claim(keys, batch, lease_seconds) do
    """
    WITH due AS (
      SELECT id FROM search_documents
      WHERE due_at <= clock_timestamp() AND NOT held AND resource = ANY($1)
        AND (lease_token IS NULL OR lease_expires_at <= clock_timestamp()
             OR requested_generation > lease_generation)
      ORDER BY due_at, id
      LIMIT $2
      FOR UPDATE SKIP LOCKED
    )
    UPDATE search_documents AS d
    SET lease_token = gen_random_uuid(),
        lease_generation = d.requested_generation,
        lease_expires_at = clock_timestamp() + $3::int * interval '1 second',
        due_at = clock_timestamp() + $3::int * interval '1 second'
    FROM due WHERE d.id = due.id
    RETURNING #{@claim_columns}
    """
    |> query!([keys, batch, lease_seconds])
    |> claims()
  end

  @doc "Claims held manual work for one target, optionally limited to source IDs."
  def claim_held(key, source_ids, settings, cursor) do
    """
    WITH held AS (
      SELECT id FROM search_documents
      WHERE resource = $1 AND held AND requested_generation > satisfied_generation
        AND ($2::text[] IS NULL OR source_id = ANY($2))
        AND (lease_token IS NULL OR lease_expires_at <= clock_timestamp())
        AND id > $4
      ORDER BY id LIMIT $5
      FOR UPDATE SKIP LOCKED
    )
    UPDATE search_documents AS d
    SET lease_token = gen_random_uuid(),
        lease_generation = d.requested_generation,
        lease_expires_at = clock_timestamp() + $3::int * interval '1 second'
    FROM held WHERE d.id = held.id
    RETURNING #{@claim_columns}
    """
    |> query!([key, source_ids, settings.lease_seconds, cursor, settings.batch_size])
    |> claims()
  end

  defp claims(%{rows: rows}) do
    for [id, key, account, source_id, token, generation] <- rows do
      %{
        id: id,
        key: key,
        account: account,
        source_id: source_id,
        token: token,
        generation: generation
      }
    end
  end

  @doc "Reads the active version's content hash and definition for the unchanged path."
  def active_hash(document_id) do
    case query!(
           """
           SELECT v.content_hash FROM search_documents d
           JOIN search_document_versions v ON v.id = d.active_version_id
           WHERE d.id = $1
           """,
           [document_id]
         ).rows do
      [[hash]] -> hash
      [] -> nil
    end
  end

  @doc "Reads dependency epochs, treating absent keys as zero."
  def epochs([]), do: %{}

  def epochs(keys) do
    current =
      Map.new(
        query!("SELECT key, epoch FROM search_dependency_epochs WHERE key = ANY($1)", [keys]).rows,
        fn [key, epoch] -> {key, epoch} end
      )

    Map.new(keys, &{&1, Map.get(current, &1, 0)})
  end

  @doc "Builds an inactive version and its passages outside the publication lock."
  def insert_version(claim, extraction) do
    {:ok, id} =
      Repo.transaction(fn ->
        %{rows: [[id]]} =
          query!(
            """
            INSERT INTO search_document_versions
              (document_id, generation, title, content, metadata, language, content_hash,
               definition_version, dependencies, retrievable, search_vector)
            VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10,
              setweight(to_tsvector('simple', $11), 'A') ||
              setweight(to_tsvector('simple', $12), 'B') ||
              setweight(to_tsvector('simple', $13), 'C') ||
              setweight(to_tsvector('simple', $14), 'D'))
            RETURNING id
            """,
            [
              claim.id,
              claim.generation,
              extraction.title,
              extraction.content,
              extraction.metadata,
              extraction.language,
              extraction.hash,
              extraction.definition_version,
              extraction.dependencies,
              extraction.retrievable
              | Enum.map(~w(A B C D), &Map.get(extraction.weighted, &1, ""))
            ]
          )

        insert_chunks(id, extraction.chunks)
        id
      end)

    id
  end

  defp insert_chunks(_, []), do: :ok

  defp insert_chunks(version_id, chunks) do
    query!(
      """
      INSERT INTO search_chunks
        (version_id, position, section, text, start_offset, end_offset, token_count,
         content_hash, search_vector)
      SELECT $1, u.position, u.section, u.text, u.start_offset, u.end_offset, u.tokens,
        sha256(convert_to(u.text, 'UTF8')),
        setweight(to_tsvector('simple', coalesce(u.section, '')), 'B') ||
          setweight(to_tsvector('simple', u.text), 'C')
      FROM unnest($2::int[], $3::text[], $4::text[], $5::int[], $6::int[], $7::int[])
        AS u(position, section, text, start_offset, end_offset, tokens)
      """,
      [
        version_id,
        Enum.map(chunks, & &1.position),
        Enum.map(chunks, & &1.section),
        Enum.map(chunks, & &1.text),
        Enum.map(chunks, & &1[:start]),
        Enum.map(chunks, & &1[:end]),
        Enum.map(chunks, & &1.tokens)
      ]
    )

    :ok
  end

  @doc "Deletes an inactive version built by a rejected pass."
  def discard_version(id) do
    query!(
      """
      DELETE FROM search_document_versions v
      WHERE v.id = $1 AND NOT EXISTS (SELECT 1 FROM search_documents d WHERE d.active_version_id = v.id)
      """,
      [id]
    )

    :ok
  end

  @doc """
  Locks the identity and publishes only when the claimed generation, lease and
  dependency epochs are all still current. Returns `:published`, `:superseded`
  or `:stale`. Outcomes are `:deleted`, `{:unchanged, extraction}` or
  `{:version, id, extraction}`.
  """
  def publish(claim, outcome) do
    {:ok, result} = Repo.transaction(fn -> decide(claim, outcome) end)

    case result do
      :published -> :ok
      :superseded -> release_lease(claim)
      :stale -> release_lease(claim, :reschedule)
    end

    result
  end

  defp decide(claim, outcome) do
    %{rows: [[requested, lease]]} =
      query!(
        "SELECT requested_generation, lease_token::text FROM search_documents WHERE id = $1 FOR UPDATE",
        [claim.id]
      )

    dependencies = dependencies(outcome)

    cond do
      requested != claim.generation or (claim.token != nil and lease != claim.token) ->
        :superseded

      !current_epochs?(dependencies) ->
        :stale

      true ->
        apply_outcome(claim, outcome)
        :published
    end
  end

  defp current_epochs?(dependencies) when map_size(dependencies) == 0, do: true

  defp current_epochs?(dependencies) do
    # Materialize epoch zero too: a missing row cannot be locked against the
    # first invalidation. Hold shared locks through the active pointer swap.
    keys = Map.keys(dependencies)

    query!(
      """
      INSERT INTO search_dependency_epochs (key, epoch)
      SELECT k, 0 FROM unnest($1::text[]) k ORDER BY k ON CONFLICT DO NOTHING
      """,
      [keys]
    )

    rows =
      query!(
        """
        SELECT key, epoch FROM search_dependency_epochs WHERE key = ANY($1) ORDER BY key FOR SHARE
        """,
        [keys]
      ).rows

    Map.new(rows, &List.to_tuple/1) == dependencies
  end

  defp dependencies({:version, _, extraction}), do: extraction.dependencies
  defp dependencies({:unchanged, extraction}), do: extraction.dependencies
  defp dependencies(:deleted), do: %{}

  defp apply_outcome(claim, :deleted) do
    finish(claim, nil, "deleted", true)
  end

  defp apply_outcome(claim, {:unchanged, extraction}) do
    query!(
      """
      UPDATE search_document_versions v SET dependencies = $2, generation = $3
      FROM search_documents d WHERE d.id = $1 AND v.id = d.active_version_id
      """,
      [claim.id, extraction.dependencies, claim.generation]
    )

    %{rows: [[active]]} =
      query!("SELECT active_version_id FROM search_documents WHERE id = $1", [claim.id])

    finish(claim, active, "ready", false)
  end

  defp apply_outcome(claim, {:version, id, _}) do
    finish(claim, id, "ready", false)
  end

  defp finish(claim, version, status, deleted?) do
    # decide/2 holds the identity lock. A synchronous publication supersedes any outstanding lease.
    query!(
      """
      UPDATE search_documents SET
        active_version_id = $2, satisfied_generation = $3, status = $4,
        deleted = $5, held = false, attempts = 0,
        published_at = CASE WHEN active_version_id IS DISTINCT FROM $2 OR published_at IS NULL
          THEN clock_timestamp() ELSE published_at END,
        last_error = NULL, due_at = NULL, updated_at = clock_timestamp(),
        lease_generation = NULL, lease_expires_at = NULL, lease_token = NULL
      WHERE id = $1
      """,
      [claim.id, version, claim.generation, status, deleted?]
    )
  end

  defp release_lease(claim, action \\ :release)

  defp release_lease(%{token: nil} = claim, :reschedule) do
    query!(
      "UPDATE search_documents SET due_at = clock_timestamp() WHERE id = $1 AND requested_generation = $2",
      [claim.id, claim.generation]
    )

    :ok
  end

  defp release_lease(%{token: nil}, :release), do: :ok

  defp release_lease(claim, action) do
    query!(
      """
      UPDATE search_documents SET
        lease_token = NULL, lease_generation = NULL, lease_expires_at = NULL,
        due_at = CASE WHEN $3 OR requested_generation > satisfied_generation
          THEN clock_timestamp() END
      WHERE id = $1 AND lease_token = $2::text::uuid
      """,
      [claim.id, claim.token, action == :reschedule]
    )

    :ok
  end

  @doc """
  Records a failed attempt for the owned lease and claimed generation, with
  exponential backoff. After `max_attempts` the identity is marked failed for
  repair. Superseded work only releases its lease.
  """
  def fail(claim, error, max_attempts) do
    %{num_rows: count} =
      query!(
        """
        UPDATE search_documents SET
          lease_token = NULL, lease_generation = NULL, lease_expires_at = NULL,
          attempts = attempts + 1, last_error = $3,
          status = CASE WHEN attempts + 1 >= $4 THEN 'failed' ELSE status END,
          due_at = CASE WHEN attempts + 1 >= $4 THEN NULL
            ELSE clock_timestamp() + least(3600, 5 * power(2, attempts)) * interval '1 second' END
        WHERE id = $1 AND lease_token = $2::text::uuid AND requested_generation = $5
        """,
        [claim.id, claim.token, error, max_attempts, claim.generation]
      )

    if count == 0, do: release_lease(claim)
    :ok
  end

  @doc "Claims due dependency enumerations."
  def claim_fanouts(keys, batch, lease_seconds) do
    """
    WITH due AS (
      SELECT id FROM search_dependency_fanouts
      WHERE resource = ANY($1) AND due_at <= clock_timestamp()
        AND (lease_token IS NULL OR lease_expires_at <= clock_timestamp())
      ORDER BY due_at, id LIMIT $2
      FOR UPDATE SKIP LOCKED
    )
    UPDATE search_dependency_fanouts AS f
    SET lease_token = gen_random_uuid(),
        lease_expires_at = clock_timestamp() + $3::int * interval '1 second',
        due_at = clock_timestamp() + $3::int * interval '1 second'
    FROM due WHERE f.id = due.id
    RETURNING f.id, f.resource, f.dependency, f.parent_id, f.epoch, f.cursor, f.lease_token::text
    """
    |> query!([keys, batch, lease_seconds])
    |> Map.fetch!(:rows)
    |> Enum.map(fn [id, key, dependency, parent, epoch, cursor, token] ->
      %{
        id: id,
        key: key,
        dependency: dependency,
        parent: parent,
        epoch: epoch,
        cursor: cursor,
        token: token
      }
    end)
  end

  @doc """
  Advances or finishes an enumeration. A newer epoch has already reset the
  cursor, so a stale pass only releases its lease.
  """
  def advance_fanout(fanout, cursor) do
    sql =
      if cursor == :done,
        do:
          "DELETE FROM search_dependency_fanouts WHERE id = $1 AND lease_token = $2::text::uuid AND epoch = $3",
        else: """
        UPDATE search_dependency_fanouts SET cursor = $4, lease_token = NULL,
          lease_expires_at = NULL, due_at = clock_timestamp()
        WHERE id = $1 AND lease_token = $2::text::uuid AND epoch = $3
        """

    params =
      [fanout.id, fanout.token, fanout.epoch] ++ if(cursor == :done, do: [], else: [cursor])

    if query!(sql, params).num_rows == 0 do
      query!(
        """
        UPDATE search_dependency_fanouts SET lease_token = NULL, lease_expires_at = NULL,
          due_at = clock_timestamp()
        WHERE id = $1 AND lease_token = $2::text::uuid
        """,
        [fanout.id, fanout.token]
      )
    end

    :ok
  end
end
