defmodule GoodBase.Search.Indexing.Pipeline do
  @moduledoc """
  Processes claimed identities: extract from one snapshot, build an inactive
  version off the active one, then publish atomically only if the claim is
  still current. Every outcome is idempotent on redelivery.
  """
  require Logger
  alias GoodBase.Search.Indexing.{Extract, Store, Target}
  alias GoodBase.Search.{Maintenance, Metrics}
  alias GoodBase.Search.Vectors.Job, as: EmbeddingJob

  @doc "Settings for the drain, with defaults."
  def settings do
    opts = Application.get_env(:goodbase_search, GoodBase.Search.Indexing, [])

    %{
      batch_size: Keyword.get(opts, :batch_size, 100),
      lease_seconds: Keyword.get(opts, :lease_seconds, 300),
      max_attempts: Keyword.get(opts, :max_attempts, 5),
      scheduled_interval: Keyword.get(opts, :scheduled_interval, 3_600_000),
      drain_interval: Keyword.get(opts, :drain_interval, 5_000)
    }
  end

  @doc """
  Claims and processes one bounded batch for the given targets. Returns counts
  by outcome. Dependency enumerations run first so they request fresh work.
  """
  def drain_once(targets \\ Target.async())
  def drain_once([]), do: %{}

  def drain_once(targets) do
    settings = settings()
    by_key = Map.new(targets, &{&1.key, &1})
    enumerate(by_key, settings)

    {results, scheduled} =
      by_key
      |> Map.keys()
      |> Store.claim(settings.batch_size, settings.lease_seconds)
      |> Enum.map_reduce([], fn claim, ids ->
        case publish(Map.fetch!(by_key, claim.key), claim, settings) do
          {:published, id} -> {:published, [id | ids]}
          result -> {result, ids}
        end
      end)

    if scheduled != [], do: EmbeddingJob.schedule_missing(scheduled)
    Enum.frequencies(results)
  end

  @doc "Drains until no due work remains or `max_batches` is reached."
  def drain(targets \\ Target.async(), max_batches \\ 1_000) do
    Enum.reduce_while(1..max_batches, %{}, fn _, acc ->
      case drain_once(targets) do
        counts when map_size(counts) == 0 -> {:halt, acc}
        counts -> {:cont, Map.merge(acc, counts, fn _, a, b -> a + b end)}
      end
    end)
  end

  @doc "Processes one claim and reports `:published`, `:superseded`, `:stale` or `:failed`."
  def process(target, claim, settings \\ settings()) do
    case publish(target, claim, settings) do
      {:published, id} ->
        EmbeddingJob.schedule_missing([id])
        :published

      result ->
        result
    end
  end

  defp publish(target, claim, settings) do
    Metrics.measure(
      :index,
      %{resource: target.key, account_id: claim.account},
      fn ->
        process_claim(target, claim, settings)
      end
    )
  end

  defp process_claim(target, claim, settings) do
    outcome = outcome(target, claim)
    result = Store.publish(claim, outcome)
    with {:version, id, _} when result != :published <- outcome, do: Store.discard_version(id)

    cond do
      not target.embeddings or result != :published or outcome == :deleted ->
        result

      match?(%{track: :scheduled}, target.index) ->
        {:published, claim.id}

      true ->
        EmbeddingJob.schedule()
        result
    end
  rescue
    error ->
      class = inspect(error.__struct__)
      Logger.warning("search indexing failed for #{target.key}: #{class}")
      Store.fail(claim, class, settings.max_attempts)
      :failed
  end

  defp outcome(target, claim) do
    case Extract.run(target, claim) do
      :deleted -> :deleted
      %{hash: hash, active_hash: hash} = extraction -> {:unchanged, extraction}
      extraction -> {:version, Store.insert_version(claim, extraction), extraction}
    end
  end

  defp enumerate(by_key, settings) do
    keys = for {key, %{kind: :resource}} <- by_key, do: key

    for fanout <- Store.claim_fanouts(keys, 10, settings.lease_seconds) do
      target = Map.fetch!(by_key, fanout.key)

      dep =
        Enum.find(
          target.index.dependencies,
          &(fanout.dependency in [Atom.to_string(&1.name), &1[:membership]])
        )

      cursor = if dep, do: enumerate_page(target, dep, fanout, settings.batch_size), else: :done
      Store.advance_fanout(fanout, cursor)
    end
  end

  defp enumerate_page(target, dep, fanout, batch) do
    %{schema: schema, pk: pk, index: index} = target
    source = &~s("#{schema.__schema__(:field_source, &1)}")
    pk_type = Maintenance.sql_type(schema, pk)
    predicate = fanout_predicate(schema, dep, fanout, source.(dep.key))
    account = if index.account, do: "#{source.(index.account)}::text", else: "NULL::text"

    %{rows: rows} =
      Store.query!(
        """
        SELECT #{source.(pk)}::text, #{account} FROM "#{index.table}" AS src
        WHERE #{predicate}
          AND ($2::text IS NULL OR #{source.(pk)} > CAST($2::text AS #{pk_type}))
        ORDER BY src.#{source.(pk)} LIMIT $3
        """,
        [fanout.parent, fanout.cursor, batch]
      )

    for [id, account] <- rows,
        do: Store.request(target.key, account, id, false, target.sync == :manual)

    case List.last(rows) do
      [last, _] when length(rows) == batch -> last
      _ -> :done
    end
  end

  defp fanout_predicate(schema, %{cardinality: :many_to_many} = dep, fanout, column)
       when dep.membership != fanout.dependency do
    related = schema.__schema__(:association, dep.name).related
    type = Maintenance.sql_type(related, dep.related_key)

    """
    #{column} IN (SELECT "#{dep.owner_column}" FROM "#{dep.join_table}"
      WHERE "#{dep.related_column}" = CAST($1::text AS #{type}))
    """
  end

  defp fanout_predicate(schema, dep, _, column),
    do: "#{column} = CAST($1::text AS #{Maintenance.sql_type(schema, dep.key)})"
end
