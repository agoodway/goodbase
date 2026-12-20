defmodule GoodBase.Search.VectorBenchmark do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Repo, TestEnv}
  alias GoodBase.Search.{Indexed, Vectors}
  alias GoodBase.Search.Vectors.{Batch, Model}

  defmodule Docs do
    use GoodBase.Search.Collection, name: :benchmark_docs, sync: :sync

    retrieval do
      embeddings(true)
    end

    def authorized?(_), do: true
    def can_write?(_, _), do: true
  end

  defmodule Provider do
    @behaviour Torus.Embedding
    def embedding_model(opts), do: opts[:model]

    def generate(terms, _) do
      for term <- terms do
        Pgvector.new(for <<x <- :crypto.hash_xof(:shake256, term, 384 * 8)>>, do: x - 127.5)
      end
    end
  end

  if System.get_env("SEARCH_VECTOR_BENCH") != "1",
    do: @moduletag(skip: "requires a disposable vector benchmark database")

  @tag timeout: 300_000
  test "exact ranking and local batch throughput" do
    :ok = Sandbox.checkout(Repo, ownership_timeout: 300_000)
    TestEnv.put_env_on_exit(:goodbase_search, :collections, [Docs])

    TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, %{
      "bench" => [
        provider: Provider,
        model: "local",
        dimensions: 384,
        cutoff: 1.0,
        external: false
      ]
    })

    broad = %{account: %{id: Ecto.UUID.generate()}}
    narrow = %{account: %{id: Ecto.UUID.generate()}}
    {:ok, _, [{target, _}] = inputs} = Indexed.prepare(broad, "needle", resources: [Docs])
    seed(broad, narrow, target)
    {:ok, _} = Vectors.stage("bench")
    {:ok, model} = Model.config("bench")

    {us, _} =
      :timer.tc(fn ->
        for _ <- 1..40, do: assert({:ok, 500} = Batch.run(model, 500))
      end)

    IO.puts("#{round(20_000 * 1_000_000 / us)} chunks/s")
    Repo.query!("ANALYZE search_embeddings")
    {:ok, _} = Vectors.activate("bench", evaluated: true)

    for {scope, size} <- [{broad, 19_900}, {narrow, 100}], strategy <- [:semantic, :hybrid] do
      run = fn -> Vectors.retrieve(scope, inputs, "needle", strategy, 10) end
      assert {:ok, rows, %{total: ^size, embedded: ^size}} = explain(run)
      assert length(rows) == 10
      if strategy == :semantic, do: assert(Enum.map(rows, & &1.id) == nearest(scope))

      times =
        for _ <- 1..20 do
          {elapsed, {:ok, ^rows, _}} = :timer.tc(run)
          elapsed / 1000
        end

      sorted = Enum.sort(times)
      IO.puts("#{size} #{strategy} p50/p95 ms: #{Enum.at(sorted, 9)} / #{Enum.at(sorted, 18)}")
    end

    compare_indexes()
  end

  defp nearest(scope) do
    [vector] = Provider.generate(["needle"], [])

    result =
      Repo.query!(
        """
        SELECT d.source_id FROM search_documents d
        JOIN search_chunks c ON c.version_id=d.active_version_id
        JOIN search_embeddings e ON e.chunk_id=c.id
        WHERE d.account_id=$1 AND e.model_id='bench' AND (e.embedding <=> $2) < 1.0
        ORDER BY e.embedding <=> $2, c.id LIMIT 10
        """,
        [Ecto.UUID.dump!(scope.account.id), vector]
      )

    Enum.map(result.rows, &hd/1)
  end

  defp compare_indexes do
    sql = """
    SELECT chunk_id FROM search_embeddings WHERE model_id='bench'
    ORDER BY embedding::vector(384) <=> $1 LIMIT 10
    """

    queries = Provider.generate(Enum.map(1..20, &"question #{&1}"), [])
    exact = neighbors(sql, queries, "exact")

    for method <- ["ivfflat", "hnsw"] do
      Repo.query!(
        """
        CREATE INDEX bench_ann ON search_embeddings USING #{method}
          ((embedding::vector(384)) vector_cosine_ops) WHERE model_id='bench'
        """,
        [],
        timeout: 120_000
      )

      approximate = neighbors(sql, queries, method)

      hits =
        Enum.sum_by(Enum.zip(exact, approximate), fn {expected, found} ->
          Enum.count(found, &(&1 in expected))
        end)

      IO.puts("#{method} recall: #{hits}/200")
      Repo.query!("DROP INDEX bench_ann")
    end
  end

  defp neighbors(sql, queries, label) do
    print_plan(sql, [hd(queries)])

    {us, rows} =
      :timer.tc(fn ->
        for q <- queries, do: Repo.query!(sql, [q], log: false).rows
      end)

    IO.puts("#{label} mean ms: #{us / 20_000}")
    rows
  end

  defp seed(broad, narrow, target) do
    Repo.query!(
      """
      WITH docs AS (
        INSERT INTO search_documents (account_id,resource,source_id,inserted_at,updated_at,active_version_id)
        SELECT CASE WHEN i%200=0 THEN $1::uuid ELSE $2::uuid END,$3,i::text,now(),now(),
          nextval('search_document_versions_id_seq')
        FROM generate_series(1,20000) i RETURNING id,source_id,active_version_id
      ), versions AS (
        INSERT INTO search_document_versions
          (id,document_id,generation,content,content_hash,definition_version,retrievable,search_vector)
        SELECT active_version_id,id,0,CASE WHEN source_id::int%101=0 THEN 'needle ' ELSE 'hay ' END || source_id,
          md5(source_id)::bytea,$4,true,''::tsvector FROM docs RETURNING *
      )
      INSERT INTO search_chunks (version_id,position,text,token_count,content_hash,search_vector)
      SELECT id,0,content,2,content_hash,to_tsvector('simple',content) FROM versions
      """,
      [
        Ecto.UUID.dump!(narrow.account.id),
        Ecto.UUID.dump!(broad.account.id),
        target.key,
        target.definition_version
      ]
    )

    Repo.query!("SET CONSTRAINTS ALL IMMEDIATE")
    Repo.query!("ANALYZE search_documents, search_document_versions, search_chunks")
  end

  def capture(_, _, meta, owner) do
    if self() == owner and String.contains?(meta.query, "<=>"),
      do: send(owner, {:rank, meta.query, meta.params})
  end

  defp explain(run) do
    :ok = :telemetry.attach(__MODULE__, [:goodbase, :repo, :query], &__MODULE__.capture/4, self())

    result =
      try do
        run.()
      after
        :telemetry.detach(__MODULE__)
      end

    assert_received {:rank, sql, params}
    print_plan(sql, params)
    result
  end

  defp print_plan(sql, params) do
    plan = Repo.query!("EXPLAIN (ANALYZE, BUFFERS, TIMING OFF) " <> sql, params, log: false)
    for [line] <- plan.rows, do: IO.puts(String.slice(line, 0, 152))
  end
end
