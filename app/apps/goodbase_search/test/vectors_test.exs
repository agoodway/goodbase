defmodule GoodBase.Search.VectorsTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Repo, Search, TestEnv}
  alias GoodBase.Search.{Evaluation, Indexed, Operations, Vectors}
  alias GoodBase.Search.Indexing.Chunker
  alias GoodBase.Search.Vectors.{Job, Model}
  alias PgFlow.Worker.Bootstrap

  defmodule Docs do
    use GoodBase.Search.Collection, name: :vector_docs, sync: :sync

    metadata([:url])

    retrieval do
      chunk_by(:auto, max_tokens: 512, overlap: 64)
      embeddings(true)
      external_embedding(true)
    end

    def authorized?(_), do: true
    def can_write?(_, _), do: true
  end

  defmodule Local do
    use GoodBase.Search.Collection, name: :local_docs, sync: :sync

    retrieval do
      embeddings(true)
    end

    def authorized?(_), do: true
    def can_write?(_, _), do: true
  end

  defmodule Note do
    use Ecto.Schema

    schema "vector_notes" do
      field :title, :string
      field :body, :string
    end
  end

  defmodule Notes do
    use GoodBase.Search.Resource, schema: Note
    field :title

    index do
      track(:explicit)
      sync(:sync)
      retrieval(true)
      content(& &1.title)
      retrieval_content(& &1.body)
      embeddings(true)
      external_embedding(true)
    end

    def query(_), do: Note
  end

  defmodule Provider do
    @behaviour Torus.Embedding
    def embedding_model(opts), do: opts[:model]

    def generate(terms, opts) do
      send(self(), {:called, opts[:model], terms})
      if Process.get(:offline), do: raise("offline")

      callback = Process.delete({:during_embedding, terms})
      if callback, do: callback.()

      for term <- terms do
        x = coordinate(term)
        if opts[:model] == "A", do: Pgvector.new([1.0, x]), else: Pgvector.new([1.0, x, 0.0])
      end
    end

    defp coordinate(term) do
      cond do
        String.contains?(term, "denied") -> 0.0
        String.contains?(term, "Refunds") -> 0.2
        String.contains?(term, "Annual") -> 0.7
        String.contains?(term, "INV-1042") -> 0.0
        String.contains?(term, "parental") -> 8.0
        true -> 4.0
      end
    end
  end

  defp scope, do: %{account: %{id: Ecto.UUID.generate()}}

  defp put(s, id, content),
    do: Search.index!(s, Docs, %{id: id, title: "Billing", content: content})

  defp inputs(s, modules \\ [Docs]) do
    {:ok, "INV-1042", inputs} = Indexed.prepare(s, " INV-1042 ", resources: modules)
    inputs
  end

  defp retrieve(s, strategy), do: Vectors.retrieve(s, inputs(s), "INV-1042", strategy, 10)

  test "heading paths, estimated windows and byte offsets" do
    text =
      "# Billing\n## Refunds\né one three four five\n## Cancellation\nend\n## Annual plans\nyear"

    chunks = Chunker.chunk(text, {:auto, [max_tokens: 3, overlap: 1, include_headings: false]})

    assert Enum.map(chunks, &{&1.section, &1.text}) == [
             {"Billing / Refunds", "é one three"},
             {"Billing / Refunds", "three four five"},
             {"Billing / Cancellation", "end"},
             {"Billing / Annual plans", "year"}
           ]

    for c <- chunks, do: assert(binary_part(text, c.start, c.end - c.start) == c.text)
    assert [%{text: ^text}] = Chunker.chunk(text, :none)

    assert [%{text: "a\n\nb"}, %{text: "c d"}] =
             Chunker.chunk("a\n\nb\n\nc d", {:paragraph, [max_tokens: 3]})

    assert [512, 65] ==
             Enum.map(Chunker.chunk(String.duplicate("word ", 513), :tokens), & &1.tokens)
  end

  test "keyword-only deployments need no provider or vector schema" do
    :ok = Sandbox.checkout(Repo)
    s = scope()
    put(s, "one", "INV-1042")
    assert {:ok, [%{id: "one"}], nil} = retrieve(s, :keyword)
    assert {:error, :disabled} = retrieve(s, :hybrid)
    TestEnv.put_env_on_exit(:goodbase_search, :retention, seconds: 1, protected_versions: [])

    assert {:error, :invalid_retention_or_batch} =
             Operations.prune(Docs, vector: true, delete: true)

    unless Vectors.status().installed do
      assert {:error, :not_installed} = Operations.prune(Docs, vectors: true, delete: true)
    end

    refute_received {:called, _, _}
  end

  describe "optional pgvector installation" do
    if System.get_env("SEARCH_VECTOR_TEST") != "1",
      do: @describetag(skip: "requires priv/vector_migrations")

    setup do
      :ok = Sandbox.checkout(Repo)
      assert %{installed: true, enabled: false} = Vectors.status()
      TestEnv.put_env_on_exit(:goodbase_search, :collections, [Docs, Local])

      TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, %{
        "a" => [
          provider: Provider,
          model: "A",
          dimensions: 2,
          distance: :l2_distance,
          cutoff: 1.0,
          external: false
        ],
        "b" => [provider: Provider, model: "B", dimensions: 3, cutoff: 0.2]
      })

      %{s: scope()}
    end

    test "partial vector migrations block serving but preserve rollback protection" do
      activate("a")
      activate("b")
      Repo.query!("ALTER TABLE search_embedding_failures RENAME TO pending_failures")

      assert {:error, :not_installed} = Vectors.check()
      assert {:ok, true} = Repo.transaction(&Vectors.protected?/0)
    end

    test "evaluation measures query calls and distinguishes keyword fallback", %{s: s} do
      put(s, "guide", "Refunds")
      activate("a")

      opts = [
        resource: Docs,
        k: 1,
        unit: :source,
        strategy: :hybrid,
        approve_external: true,
        cases: [%{query: "INV-1042", expected: ["guide"]}]
      ]

      assert {:ok,
              %{degraded: false, usage: %{calls: 1, token_count_estimated: true}, cases: [hit]}} =
               Evaluation.run(s, opts)

      assert %{strategy: :hybrid, recall: 1.0, coverage: %{embedded: 1, total: 1}} = hit
      assert hit.estimated and hit.context_tokens > 0

      Process.put(:offline, true)
      assert {:ok, %{degraded: true, usage: %{calls: 1}, cases: [miss]}} = Evaluation.run(s, opts)

      assert %{strategy: :keyword, recall: +0.0, warnings: [:embedding_provider_unavailable]} =
               miss
    end

    test "vector cleanup shares one budget and keeps the active checkpoint and originals", %{s: s} do
      put(s, "one", "Refunds")
      put(s, "two", "Invoices")
      activate("a")
      activate("b")

      [[checkpoint]] =
        Repo.query!("SELECT checkpoint FROM search_embedding_models WHERE state='active'").rows

      [["one", held, one], ["two", eligible, two]] =
        Repo.query!("""
        SELECT d.source_id, d.active_version_id, c.id FROM search_documents d
        JOIN search_chunks c ON c.version_id=d.active_version_id
        WHERE d.resource='vector_docs' ORDER BY d.source_id
        """).rows

      [held_old, held_new, control] =
        for versions <- [[held, nil], [nil, held], [eligible, nil]] do
          [[id]] =
            Repo.query!(
              "INSERT INTO search_embedding_changes(resource,old_version,new_version) VALUES ('vector_docs',$1,$2) RETURNING id",
              versions
            ).rows

          id
        end

      put(s, "three", "Billing")

      [[latest]] =
        Repo.query!("SELECT max(id) FROM search_embedding_changes WHERE resource='vector_docs'").rows

      TestEnv.put_env_on_exit(:goodbase_search, :retention,
        seconds: 60,
        protected_versions: [held]
      )

      Application.put_env(:goodbase_search, :embedding_models, %{})
      assert {:error, :rollback_protected} = Operations.prune(Docs, vectors: true, delete: true)

      Repo.query!(
        "UPDATE search_embedding_models SET protected_until=now()-interval '1 day' WHERE id='a'"
      )

      assert {:ok, %{preview: true, embeddings: [{"a", ^two}], changes: [], deleted: 0}} =
               Operations.prune(Docs, vectors: true)

      Repo.query!(
        "UPDATE search_embedding_changes SET recorded_at=now()-interval '1 day' WHERE resource='vector_docs'"
      )

      assert {:ok, %{embeddings: [{"a", ^two}], changes: [], deleted: 1}} =
               Operations.prune(Docs, vectors: true, batch_size: 1, delete: true)

      assert {:ok, %{changes: [_ | _] = ids, embeddings: [], estimated_bytes: bytes}} =
               Operations.prune(Docs, vectors: true)

      assert bytes > 0
      assert control in ids
      refute held_old in ids
      refute held_new in ids
      refute checkpoint in ids
      refute latest in ids

      assert {:ok, %{changes: ^ids, deleted: n}} =
               Operations.prune(Docs, vectors: true, delete: true)

      assert n == length(ids)
      assert {:ok, %{deleted: 0}} = Operations.prune(Docs, vectors: true, delete: true)

      assert [[^checkpoint], [^held_old], [^held_new], [^latest]] =
               Repo.query!(
                 "SELECT id FROM search_embedding_changes WHERE id=ANY($1) ORDER BY id",
                 [[checkpoint, held_old, held_new, control, latest]]
               ).rows

      assert [[^one]] =
               Repo.query!("SELECT chunk_id FROM search_embeddings WHERE model_id='a'").rows

      assert [["a", 1], ["b", 2]] =
               Repo.query!(
                 "SELECT model_id,count(*) FROM search_embeddings GROUP BY model_id ORDER BY model_id"
               ).rows

      assert [[3]] =
               Repo.query!(
                 "SELECT count(*) FROM search_collection_originals WHERE collection='vector_docs'"
               ).rows
    end

    test "pruning respects a model switch even with providers disabled", %{s: s} do
      TestEnv.put_env_on_exit(:goodbase_search, :retention, seconds: 1, protected_versions: [])
      put(s, "guide", "Old terms")
      activate("a")
      opts = [resource: Docs, strategy: :keyword, count_mode: :estimated]
      assert {:ok, %{data: [citation]}} = Search.retrieve(s, "terms", opts)
      assert {:ok, _} = Search.get_passage(s, citation)
      put(s, "guide", "Refunds")
      assert {:error, :unavailable} = Search.get_passage(s, citation)
      Repo.query!("UPDATE search_document_versions SET inserted_at = now() - interval '1 day'")
      Repo.query!("UPDATE search_documents SET published_at = now() - interval '1 day'")
      assert {:ok, %{versions: [old], deleted: 0}} = Operations.prune(Docs)
      assert {:ok, _} = Operations.model(:stage, "b")
      assert {:ok, _} = Operations.model(:reembed, "b")

      assert {:ok, %{active: "b"}} =
               Operations.model(:activate, "b", evaluated: true, rollback_seconds: 60)

      Application.put_env(:goodbase_search, :embedding_models, %{})
      assert %{installed: true, enabled: false} = Operations.vectors()
      assert {:error, :rollback_protected} = Operations.prune(Docs, delete: true)
      Repo.query!("UPDATE search_embedding_models SET protected_until = now() WHERE id = 'a'")
      assert {:ok, %{versions: [^old], deleted: 1}} = Operations.prune(Docs, delete: true)
      assert {:ok, %{versions: []}} = Operations.prune(Docs)
      assert {:error, :unavailable} = Search.get_passage(s, citation)
      assert {:ok, [%{id: "guide"}]} = Search.retrieve(s, "Refunds", resource: Docs)
    end

    test "authorized Torus branch ranks, missing vectors, threshold, staging and cutover", %{s: s} do
      denied = scope()
      for i <- 1..12, do: put(denied, "denied#{i}", "denied INV-1042 INV-1042")
      put(s, "refunds", "Refunds")
      put(s, "annual", "Annual")
      activate("a")
      add_missing(s)
      question = "Why was I charged twice for INV-1042?"
      assert {:ok, hits, _} = Vectors.retrieve(s, inputs(s), question, :hybrid, 10)
      assert Enum.any?(hits, &(&1.id == "invoice"))

      assert {:ok, [], %{total: 10, embedded: 2}} =
               Vectors.retrieve(s, inputs(s), "parental leave", :hybrid, 10)

      assert {:ok, [], %{total: 0, embedded: 0}} = retrieve(scope(), :semantic)
      probe(s, "a", 0.5)
      assert {:ok, %{active: "a"}} = Vectors.stage("b")
      assert {:ok, _} = Vectors.reembed("b")
      assert {:ok, rows, %{embedded: 2}} = retrieve(s, :hybrid)
      assert length(rows) == 2
      assert {:ok, %{active: "b"}} = Vectors.activate("b", evaluated: true)
      restore_missing_embeddings("b")
      probe(s, "b", 0.05)
    end

    test "a model switch during query embedding invalidates the in-flight vector", %{s: s} do
      put(s, "guide", "Refunds")
      activate("a")
      assert {:ok, _} = Vectors.stage("b")
      assert {:ok, _} = Vectors.reembed("b")

      Process.put({:during_embedding, ["INV-1042"]}, fn ->
        Vectors.activate("b", evaluated: true)
      end)

      assert {:error, :semantic_unavailable} = retrieve(s, :semantic)
      assert_received {:called, "A", ["INV-1042"]}
      assert %{active: "b"} = Vectors.status()
      assert {:ok, [%{id: "guide"}], _} = retrieve(s, :semantic)
      assert_received {:called, "B", ["INV-1042"]}
    end

    test "hybrid and semantic citations preserve declared collection URLs", %{s: s} do
      Search.index!(s, Docs, %{id: "guide", content: "Refunds", metadata: %{url: "/help/refunds"}})

      activate("a")

      for strategy <- [:hybrid, :semantic] do
        opts = [resource: Docs, strategy: strategy, count_mode: :estimated]

        assert {:ok, %{strategy: ^strategy, data: [%{source_id: "guide", path: "/help/refunds"}]}} =
                 Search.retrieve(s, "INV-1042", opts)
      end
    end

    test "producer-only publication queues no content", %{s: s} do
      assert {:ok, _} = Bootstrap.prepare(Repo, Job.__pgflow_definition__())
      TestEnv.put_env_on_exit(:goodbase, :selected_workloads, MapSet.new())
      TestEnv.put_env_on_exit(:goodbase, PgFlow, repo: Repo)
      put(s, "doc", "private content")

      assert [[%{}]] ==
               Repo.query!(
                 "SELECT input FROM pgflow.runs WHERE flow_slug='goodbase_search_embed'"
               ).rows
    end

    test "transient failures remain resumable", %{s: s} do
      activate("a")
      put(s, "doc", "private content")
      Process.put(:offline, true)
      assert_raise RuntimeError, "Embedding provider unavailable", fn -> Job.perform(%{}, %{}) end
      Process.delete(:offline)
      assert %{"embedded" => 1} = Job.perform(%{}, %{})
    end

    test "dimension drift cannot replace the serving model", %{s: s} do
      activate("a")
      models = put_in(Model.configured(), ["b", :dimensions], 2)
      Application.put_env(:goodbase_search, :embedding_models, models)
      assert {:ok, _} = Vectors.stage("b")
      assert {:error, :evaluation_required} = Vectors.activate("b", [])
      assert {:error, :incompatible_model} = Vectors.activate("b", evaluated: true)
      assert %{active: "a"} = Vectors.status()

      Application.put_env(
        :goodbase_search,
        :embedding_models,
        put_in(models, ["a", :dimensions], 3)
      )

      assert {:error, :incompatible_model} = Vectors.check()
      assert {:error, :semantic_unavailable} = retrieve(s, :semantic)
    end

    test "disabled providers cannot remove protection; the deadline closes rollback" do
      activate("a")
      activate("b")
      models = Model.configured()
      Application.put_env(:goodbase_search, :embedding_models, %{})
      assert %{enabled: false, installed: true, active: "b"} = Vectors.status()
      assert {:ok, true} = Repo.transaction(&Vectors.protected?/0)

      Repo.query!(
        "UPDATE search_embedding_models SET protected_until=clock_timestamp()-interval '1 second' WHERE id='a'"
      )

      assert {:ok, false} = Repo.transaction(&Vectors.protected?/0)
      Application.put_env(:goodbase_search, :embedding_models, models)
      assert {:error, :rollback_unavailable} = Vectors.rollback("a")
    end

    test "inferred resource titles and human index content never enter embedding inputs" do
      TestEnv.put_env_on_exit(:goodbase_search, :resources, [Notes])

      Repo.query!(
        "CREATE TEMP TABLE vector_notes (id bigserial PRIMARY KEY, title text, body text)"
      )

      note = Repo.insert!(%Note{title: "human only", body: "approved body"})
      Search.index!(Notes, note)
      activate("b")
      assert_received {:called, "B", ["approved body"]}
      assert_received {:called, "B", ["configuration check"]}
      refute_received {:called, _, _}
    end

    test "external processing checks the entire request and excludes local documents", %{s: s} do
      Search.index!(s, Local, %{id: "secret", content: "local content"})
      activate("b")
      assert_received {:called, "B", ["configuration check"]}

      for modules <- [[Docs, Local], [Local, Docs]] do
        assert {:error, :external_embedding_denied} =
                 Vectors.retrieve(s, inputs(s, modules), "shared", :hybrid, 10)
      end

      assert :ok = Vectors.check()
      refute_received {:called, _, _}
    end

    test "reuse, protected rollback, outage and publication during final verification", %{s: s} do
      put(s, "guide", "# Refunds\nold\n# Annual\nkeep")
      put(s, "remove", "delete me")
      activate("a")
      put(s, "guide", "# Refunds\nnew\n# Annual\nkeep")
      assert %{"embedded" => 1} = Job.perform(%{}, %{})
      assert %{models: [%{embedded: 3, total: 3}]} = Vectors.status()
      assert_received {:called, "A", ["Billing\nRefunds\n# Refunds\nnew"]}
      assert {:ok, _} = Vectors.stage("b")
      assert {:error, :not_ready} = Vectors.activate("b", evaluated: true)
      activate("b")
      assert {:ok, true} = Repo.transaction(&Vectors.protected?/0)
      put(s, "guide", "Refunds latest")
      put(s, "added", "Annual")
      Search.delete!(s, Docs, "remove")
      Process.put(:offline, true)
      assert {:error, :embedding_provider_unavailable} = Vectors.rollback("a")
      assert {:error, :embedding_provider_unavailable} = retrieve(s, :semantic)
      assert {:ok, [_], nil} = Vectors.retrieve(s, inputs(s), "latest", :keyword, 10)
      Process.delete(:offline)
      assert {:ok, %{active: "b"}} = Vectors.rollback("a", limit: 1)

      Process.put({:during_embedding, ["configuration check"]}, fn ->
        put(s, "late", "Refunds concurrent")
      end)

      assert {:error, :checkpoint_changed} = Vectors.rollback("a")
      assert %{active: "b"} = Vectors.status()
      assert {:ok, %{active: "a"}} = Vectors.rollback("a")
      assert {:ok, rows, %{total: 3, embedded: 3}} = retrieve(s, :semantic)
      assert Enum.sort(Enum.map(rows, & &1.id)) == ~w(added guide late)
    end
  end

  defp activate(id) do
    assert {:ok, _} = Vectors.stage(id)
    assert {:ok, _} = Vectors.reembed(id)
    assert {:ok, %{active: ^id}} = Vectors.activate(id, evaluated: true)
  end

  defp add_missing(s) do
    put(s, "invoice", "INV-1042")
    for i <- 1..7, do: put(s, "noise#{i}", "noise#{i}")
  end

  defp restore_missing_embeddings(model) do
    Repo.query!(
      """
      DELETE FROM search_embeddings e USING search_chunks c
      WHERE c.id = e.chunk_id AND e.model_id = $1 AND (c.text LIKE 'noise%' OR c.text = 'INV-1042')
      """,
      [model]
    )
  end

  defp probe(s, id, cutoff) do
    assert {:ok, rows, %{total: 10, embedded: 2}} = retrieve(s, :hybrid)

    assert Map.new(rows, &{&1.id, &1.score}) == %{
             "invoice" => 1 / 61,
             "refunds" => 1 / 61,
             "annual" => 1 / 62
           }

    assert {:ok, [%{id: "refunds"}, %{id: "annual"}], _} = retrieve(s, :semantic)

    Application.put_env(
      :goodbase_search,
      :embedding_models,
      put_in(Model.configured(), [id, :cutoff], cutoff)
    )

    assert {:ok, rows, %{total: 10, embedded: 2}} = retrieve(s, :hybrid)
    assert Map.new(rows, &{&1.id, &1.score}) == %{"invoice" => 1 / 61, "refunds" => 1 / 61}
  end
end
