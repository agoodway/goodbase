defmodule GoodBase.Search.Indexing.Scheduled do
  @moduledoc false
  import GoodBase.Search.Indexing.Store, only: [query!: 2]
  import GoodBase.Search.Maintenance, only: [quote_ident: 1, sql_type: 2]
  alias GoodBase.Repo

  @doc "Returns the persisted sweep checkpoint, or nil for an unscheduled or unstarted resource."
  @spec status(term()) :: map() | nil
  def status(%{index: %{track: :scheduled}, key: key}) do
    case query!(
           "SELECT phase,cursor,requested,finished_at,stop_at FROM search_sweeps WHERE resource=$1",
           [key]
         ).rows do
      [[phase, cursor, requested, finished, stop]] ->
        %{
          phase: phase,
          cursor: cursor,
          requested: requested,
          finished_at: finished,
          stop_at: stop
        }

      [] ->
        nil
    end
  end

  def status(_), do: nil

  @doc """
  Advances a scheduled sweep by at most one batch. Returns `{:ok, :busy}` if
  another worker holds the lock or `{:ok, :waiting}` if fewer than `interval`
  milliseconds have passed since the last sweep finished.
  """
  @spec advance(term(), term(), term()) :: {:ok, map() | :busy | :waiting} | {:error, term()}
  def advance(%{index: %{track: :scheduled}} = target, batch, interval)
      when batch in 1..1000 and is_integer(interval) and interval >= 0 do
    Repo.transaction(fn ->
      [[locked]] =
        query!("SELECT pg_try_advisory_xact_lock(50705, hashtext($1))", [target.key]).rows

      if locked do
        step(target, batch, interval)
      else
        :busy
      end
    end)
  end

  def advance(%{index: %{track: :scheduled}}, _, _), do: {:error, :invalid_batch_or_interval}
  def advance(_, _, _), do: {:error, :not_scheduled}

  defp step(target, batch, interval) do
    case query!(
           """
           SELECT phase,cursor,stop_at,requested,finished_at > clock_timestamp() - $2::bigint * interval '1 millisecond'
           FROM search_sweeps WHERE resource=$1
           """,
           [target.key, interval]
         ).rows do
      [[_, _, _, _, true]] ->
        :waiting

      [[phase, cursor, stop, requested, nil]] ->
        page(target, batch, phase, cursor, stop, requested)

      _ ->
        {table, pk, _, _} = source(target)

        [[stop]] =
          query!("SELECT (SELECT #{pk}::text FROM #{table} s ORDER BY #{pk} DESC LIMIT 1)", []).rows

        page(target, batch, "sources", nil, stop, 0)
    end
  end

  defp page(target, batch, phase, cursor, stop, requested) do
    [[last, scanned, count]] =
      query!(page_sql(target, phase), [target.key, cursor, stop, batch]).rows

    {next, position, bound} =
      cond do
        scanned == batch and last != stop ->
          {phase, last, stop}

        phase == "sources" ->
          [[max_id]] =
            query!("SELECT max(id)::text FROM search_documents WHERE resource=$1", [target.key]).rows

          {"identities", nil, max_id}

        true ->
          {"finished", nil, nil}
      end

    query!(
      """
      INSERT INTO search_sweeps(resource,phase,cursor,stop_at,requested,finished_at)
      VALUES ($1,$2,$3,$4,$5,CASE WHEN $2='finished' THEN clock_timestamp() END)
      ON CONFLICT (resource) DO UPDATE SET phase=excluded.phase,cursor=excluded.cursor,
        stop_at=excluded.stop_at,requested=excluded.requested,finished_at=excluded.finished_at
      """,
      [target.key, next, position, bound, requested + count]
    )

    %{
      resource: target.key,
      scanned: scanned,
      requested: count,
      phase: next,
      cursor: position,
      finished: next == "finished"
    }
  end

  defp source(%{schema: schema, pk: pk, index: index}) do
    column = &"s.#{quote_ident(schema.__schema__(:field_source, &1))}"
    account = if index.account, do: column.(index.account), else: "NULL::uuid"
    {quote_ident(index.table), column.(pk), account, sql_type(schema, pk)}
  end

  defp page_sql(target, "sources") do
    {table, pk, account, type} = source(target)

    """
    WITH page AS MATERIALIZED (
      SELECT #{pk} AS id, #{account} AS account FROM #{table} s
      WHERE ($2::text IS NULL OR #{pk} > $2::text::#{type}) AND #{pk} <= $3::text::#{type}
      ORDER BY #{pk} LIMIT $4 FOR SHARE SKIP LOCKED
    ), requests AS (
      SELECT goodbase_search_request($1,p.account,p.id::text,false,false) FROM page p
      WHERE NOT EXISTS (SELECT 1 FROM search_documents d WHERE d.resource=$1
        AND d.source_id=p.id::text AND d.account_id IS NOT DISTINCT FROM p.account
        AND (d.requested_generation <> d.satisfied_generation OR d.held OR d.status='failed'
          OR (d.lease_token IS NOT NULL AND d.lease_expires_at > statement_timestamp())))
    ) SELECT (SELECT id::text FROM page ORDER BY page.id DESC LIMIT 1),count(*),(SELECT count(*) FROM requests) FROM page
    """
  end

  defp page_sql(target, "identities") do
    {table, pk, account, type} = source(target)

    """
    WITH page AS MATERIALIZED (
      SELECT id,account_id,source_id,deleted FROM search_documents
      WHERE resource=$1 AND id > coalesce($2::text::bigint,0) AND id <= $3::text::bigint
      ORDER BY id LIMIT $4 FOR UPDATE SKIP LOCKED
    ), requests AS (
      SELECT goodbase_search_request($1,p.account_id,p.source_id,true,false) FROM page p
      WHERE NOT p.deleted AND NOT EXISTS (SELECT 1 FROM #{table} s
        WHERE #{pk}=p.source_id::#{type} AND #{account} IS NOT DISTINCT FROM p.account_id)
    ) SELECT max(id)::text,count(*),(SELECT count(*) FROM requests) FROM page
    """
  end
end
