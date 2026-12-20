defmodule GoodBase.Search.Vectors.Lifecycle do
  @moduledoc false
  import GoodBase.Search.Indexing.Store, only: [query!: 2]
  alias GoodBase.Repo
  alias GoodBase.Search.Indexing.Target
  alias GoodBase.Search.Vectors.Model

  @doc "Serializes changes to the serving pointer, recovery and pruning."
  def lock, do: query!("SELECT pg_advisory_xact_lock(50705001)", [])

  @doc "Checks retention after taking the lifecycle lock."
  def protected? do
    query!(
      """
      SELECT EXISTS (SELECT 1 FROM search_embedding_models WHERE state='recovering'
        OR protected_until > clock_timestamp() OR (state='retired' AND protected_until IS NULL))
      """,
      []
    ).rows == [[true]]
  end

  @doc "Retires a recovering model without requiring a working provider."
  def cancel(id) do
    Repo.transact(fn ->
      lock()

      case query!(
             "UPDATE search_embedding_models SET state='retired' WHERE id=$1 AND state='recovering'",
             [id]
           ) do
        %{num_rows: 1} -> {:ok, :cancelled}
        _ -> {:error, :invalid_state}
      end
    end)
  end

  @doc "Binds a rollback attempt to one recovery, even across cancellation and restart."
  def recover(m) do
    Repo.transact(fn ->
      lock()

      result =
        query!(
          """
          UPDATE search_embedding_models SET state='recovering',
            recovery=CASE WHEN state='retired' THEN recovery+1 ELSE recovery END
          WHERE id=$1 AND
            (state='recovering' OR (state='retired' AND protected_until > clock_timestamp()))
            AND EXISTS (SELECT 1 FROM search_embedding_models WHERE state='active' AND previous_id=$1)
          RETURNING recovery
          """,
          [m.id]
        )

      case result.rows do
        [[recovery]] -> checkpoint(m, recovery)
        [] -> {:error, :rollback_unavailable}
      end
    end)
  end

  @doc "Takes a short fence before scanning coverage outside the transaction."
  def begin_activation(m), do: Repo.transact(fn -> checkpoint(m, nil) end)

  # Writers take shared locks before allocating journal IDs. Fence both reads:
  # an earlier ID can still be uncommitted when a later one becomes visible.
  defp checkpoint(m, recovery) do
    sources =
      for t <- Target.registered(),
          t.embeddings and (not m.external or t.external_embedding),
          do: {t.key, t.definition_version}

    # Epoch keys use the first colon-delimited field even for namespaced targets.
    keys =
      sources
      |> Enum.flat_map(fn {key, _} -> [key, hd(String.split(key, ":", parts: 2))] end)
      |> Enum.uniq()

    with :ok <- try_lock_journal_writers(keys) do
      [[latest]] =
        query!(
          """
          SELECT coalesce(max(latest.id),0) FROM unnest($1::text[]) k
          CROSS JOIN LATERAL (
            SELECT id FROM search_embedding_changes WHERE resource=k ORDER BY id DESC LIMIT 1
          ) latest
          """,
          [keys]
        ).rows

      {:ok, %{sources: sources, latest: latest, recovery: recovery}}
    end
  end

  @doc """
  Call inside a transaction and roll it back on error: even a failed attempt
  can hold some resource locks until the transaction ends.
  """
  def try_lock_journal_writers(keys) do
    locks =
      query!(
        "SELECT pg_try_advisory_xact_lock(50705002, hashtext(k)) FROM unnest($1::text[]) k",
        [keys]
      )

    if [false] in locks.rows, do: {:error, :checkpoint_changed}, else: :ok
  end

  @doc "Rechecks the serving state and the scoped checkpoint before promotion."
  def switch(m, before, seconds) do
    Repo.transact(fn ->
      lock()
      state = if before.recovery, do: "recovering", else: "staged"

      with {:ok, ^m} <- Model.fetch(m.id, [state]),
           :ok <- allowed(m.id, before.recovery),
           {:ok, ^before} <- checkpoint(m, before.recovery) do
        promote(m.id, before.latest, seconds)
      else
        {:ok, %{latest: _}} -> {:error, :checkpoint_changed}
        {:ok, _} -> {:error, :incompatible_model}
        error -> error
      end
    end)
  end

  defp allowed(_, nil) do
    if protected?(), do: {:error, :rollback_protected}, else: :ok
  end

  defp allowed(id, recovery) do
    case query!("SELECT recovery FROM search_embedding_models WHERE id=$1", [id]).rows do
      [[^recovery]] -> :ok
      _ -> {:error, :invalid_state}
    end
  end

  defp promote(id, checkpoint, seconds) do
    previous =
      query!(
        """
        UPDATE search_embedding_models SET state='retired',checkpoint=$1,
          protected_until=clock_timestamp()+$2::integer * interval '1 second'
        WHERE state='active' RETURNING id
        """,
        [checkpoint, seconds]
      ).rows

    query!(
      """
      UPDATE search_embedding_models SET state='active',previous_id=$2,checkpoint=$3
      WHERE id=$1
      """,
      [id, List.first(List.flatten(previous)), checkpoint]
    )

    {:ok, :switched}
  end
end
