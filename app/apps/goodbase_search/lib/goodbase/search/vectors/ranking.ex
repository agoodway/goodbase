defmodule GoodBase.Search.Vectors.Ranking do
  @moduledoc false
  import Ecto.Query
  import Torus
  alias GoodBase.Repo
  alias GoodBase.Search.Indexed
  alias GoodBase.Search.Vectors.{Model, Paid}

  @doc "Coverage counts all eligible passages, including vectors outside the distance cutoff."
  def retrieve(scope, inputs, text, strategy, limit, retry_key) do
    with [[id]] <-
           Repo.query!("SELECT id FROM search_embedding_models WHERE state='active'", [],
             log: false
           ).rows,
         {:ok, m} <- Model.fetch(id, ["active"]),
         :ok <- allowed(m, inputs),
         {:ok, [vector], fresh} <- Paid.query_scoped(m, scope, text, retry_key, inputs),
         chunks = Indexed.authorized_chunks(fresh, inputs),
         {:ok, result} <- Repo.transact(fn -> rank(chunks, m, vector, text, strategy, limit) end) do
      {:ok, result, fresh}
    else
      {:error, reason}
      when reason in [
             :embedding_provider_unavailable,
             :external_embedding_denied,
             :spending_denied
           ] ->
        {:error, reason}

      _ ->
        {:error, :semantic_unavailable}
    end
  end

  defp allowed(m, inputs) do
    cond do
      m.external and not Enum.all?(inputs, fn {t, _} -> t.external_embedding end) ->
        {:error, :external_embedding_denied}

      not Enum.all?(inputs, fn {t, _} -> t.embeddings end) ->
        {:error, :semantic_unavailable}

      true ->
        :ok
    end
  end

  defp lock_active_model(id) do
    case Repo.query!(
           "SELECT id FROM search_embedding_models WHERE id=$1 AND state='active' FOR SHARE",
           [id],
           log: false
         ).rows do
      [] -> {:error, :semantic_unavailable}
      [_] -> :ok
    end
  end

  defp rank(chunks, m, vector, text, strategy, limit) do
    with :ok <- lock_active_model(m.id) do
      eligible =
        from(c in subquery(chunks),
          left_join: e in "search_embeddings",
          on: e.chunk_id == c.chunk_id and e.model_id == ^m.id,
          select: %{
            chunk_id: c.chunk_id,
            embedded: e.chunk_id,
            resource: c.resource,
            id: c.id,
            title: c.title
          }
        )

      counts =
        from(c in "eligible_chunks", select: %{total: count(), embedded: count(c.embedded)})

      ranked = query(m, vector, text, strategy, limit)

      results =
        from(t in subquery(counts),
          left_join: r in subquery(ranked),
          on: true,
          order_by: [desc: r.score, asc: r.chunk_id],
          select: {t, r}
        )
        |> with_cte("eligible_chunks", as: ^eligible, materialized: true)
        |> Repo.all(log: false)

      [{coverage, _} | _] = results
      :telemetry.execute([:goodbase, :search, :coverage, :stop], coverage, %{model_id: m.id})
      rows = for {_, row} <- results, row.chunk_id, do: Map.delete(row, :chunk_id)
      {:ok, {rows, coverage}}
    end
  end

  defp query(m, vector, text, strategy, limit) do
    join_on = predicate(m.distance, m.id, vector, m.cutoff)

    base =
      from(c in "eligible_chunks",
        left_join: e in "search_embeddings",
        on: ^join_on,
        left_join: p in "search_chunks",
        on: p.id == c.chunk_id,
        select: %{
          chunk_id: c.chunk_id,
          resource: c.resource,
          id: c.id,
          version: p.version_id,
          position: p.position,
          section: p.section,
          text: p.text,
          start: p.start_offset,
          end: p.end_offset,
          title: c.title
        }
      )

    fuse(base, m.distance, vector, text, strategy, limit)
  end

  defp any_quoted_term(text) do
    Regex.scan(~r/[\p{L}\p{N}]+(?:-[\p{L}\p{N}]+)*/u, text)
    |> Enum.map_join(" OR ", fn [term] -> ~s("#{term}") end)
  end

  # Torus 0.7 requires a literal pre_filter. Only NULLs fail the sentinel;
  # the real model threshold is bound in ON to preserve keyword-only hits.
  for {distance, operator} <- [cosine_distance: "<=>", l2_distance: "<->"] do
    defp predicate(unquote(distance), id, vector, cutoff) do
      dynamic(
        [c, e],
        e.chunk_id == c.chunk_id and e.model_id == ^id and
          fragment(
            unquote("(CASE WHEN ? = ? THEN ? #{operator} ? END) < ?"),
            e.model_id,
            ^id,
            e.embedding,
            ^vector,
            type(^cutoff, :float)
          )
      )
    end

    defp fuse(base, unquote(distance), vector, text, :hybrid, limit) do
      keywords = any_quoted_term(text)

      Torus.hybrid(
        base,
        [c, e, p],
        [
          full_text:
            {p.search_vector, keywords,
             stored: true, language: "simple", prefix_search: false, limit: limit},
          semantic:
            {e.embedding, vector, distance: unquote(distance), pre_filter: 1.0e308, limit: limit}
        ],
        primary_key: :chunk_id,
        score_key: :score,
        limit: limit
      )
    end

    defp fuse(base, unquote(distance), vector, _text, :semantic, limit) do
      Torus.hybrid(
        base,
        [c, e],
        [
          semantic:
            {e.embedding, vector, distance: unquote(distance), pre_filter: 1.0e308, limit: limit}
        ],
        primary_key: :chunk_id,
        score_key: :score,
        limit: limit
      )
    end
  end
end
