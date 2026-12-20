defmodule GoodBase.Search.VectorBatchTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Repo, Search, TestEnv}
  alias GoodBase.Search.Indexing.{Pipeline, Target}
  alias GoodBase.Search.Vectors
  alias GoodBase.Search.Vectors.{Batch, Job, Model}
  alias PgFlow.Worker.Bootstrap

  if System.get_env("SEARCH_VECTOR_TEST") != "1",
    do: @moduletag(skip: "requires priv/vector_migrations")

  defmodule Docs do
    use GoodBase.Search.Collection, name: :batch_docs, sync: :sync

    retrieval do
      embeddings(true)
    end

    def authorized?(_), do: true
    def can_write?(_, _), do: true
  end

  defmodule Note do
    use Ecto.Schema

    schema "batch_notes" do
      field :body, :string
    end
  end

  defmodule Notes do
    use GoodBase.Search.Resource, schema: Note, name: :batch_notes
    field :body

    index do
      track(:scheduled)
      freshness(:eventual)
      retrieval(true)
      retrieval_content(& &1.body)
      embeddings(true)
    end

    def query(_), do: Note
  end

  defmodule Provider do
    @behaviour Torus.Embedding
    def embedding_model(opts), do: opts[:model]

    def generate(terms, opts) do
      if Process.get(:offline), do: raise("unavailable")

      if opts[:model] == "a" and Process.get(:reject, false) and
           Enum.any?(terms, &String.contains?(&1, "bad")),
         do: raise("input rejected")

      for _ <- terms, do: Pgvector.new([1.0, 2.0])
    end
  end

  setup do
    :ok = Sandbox.checkout(Repo)
    TestEnv.put_env_on_exit(:goodbase_search, :collections, [Docs])

    models =
      for id <- ~w(a b), into: %{} do
        {id, [provider: Provider, model: id, dimensions: 2, cutoff: 1.0, external: false]}
      end

    TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, models)
    TestEnv.put_env_on_exit(:goodbase, PgFlow, false)
    assert {:ok, _} = Vectors.stage("a")
    assert {:ok, _} = Vectors.activate("a", evaluated: true)
    %{scope: %{account: %{id: Ecto.UUID.generate()}}}
  end

  defp put(scope, id), do: Search.index!(scope, Docs, %{id: id, content: id})

  defp enable_queue do
    assert {:ok, _} = Bootstrap.prepare(Repo, Job.__pgflow_definition__())
    Application.put_env(:goodbase, PgFlow, repo: Repo)
  end

  defp queued do
    Repo.query!("SELECT input FROM pgflow.runs WHERE flow_slug='goodbase_search_embed'").rows
  end

  test "unchanged publication wakes an idle worker without replacing the version", %{scope: scope} do
    put(scope, "unchanged")
    enable_queue()
    put(scope, "unchanged")
    assert [[%{}]] == queued()
    assert [[1]] == Repo.query!("SELECT count(*) FROM search_document_versions").rows
    assert %{"embedded" => 1} = Job.perform(%{}, %{})
    assert [[%{}]] == queued()
  end

  test "unchanged sweeps wake once after commit for missing vectors and skip covered notes" do
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [Notes])
    Repo.query!("CREATE TEMP TABLE batch_notes (id bigint PRIMARY KEY, body text)")
    Repo.query!("INSERT INTO batch_notes VALUES (1, 'first'), (2, 'second')")
    target = Target.new!(Notes)

    sweep = fn ->
      assert {:ok, %{requested: 2}} = Search.Maintenance.scheduled(Notes)
      assert %{published: 2} = Pipeline.drain_once([target])
      assert {:ok, %{finished: true}} = Search.Maintenance.scheduled(Notes)
    end

    sweep.()
    enable_queue()

    Repo.transaction(fn ->
      sweep.()
      assert queued() == []
    end)

    assert queued() == [[%{}]]
    assert %{"embedded" => 2} = Job.perform(%{}, %{})
    sweep.()
    assert queued() == [[%{}]]
    assert [[2]] == Repo.query!("SELECT count(*) FROM search_document_versions").rows
  end

  test "a full claim queues a continuation and a short one stops", %{scope: scope} do
    for id <- 1..33, do: put(scope, "row#{id}")
    enable_queue()
    assert %{"embedded" => 32} = Job.perform(%{}, %{})
    assert [[%{}]] == queued()
    assert %{"embedded" => 1} = Job.perform(%{}, %{})
    assert [[%{}]] == queued()
  end

  test "one rejected input stays missing without blocking siblings or another model", %{
    scope: scope
  } do
    put(scope, "bad")
    put(scope, "good")
    Process.put(:reject, true)
    enable_queue()
    assert %{"embedded" => 1} = Job.perform(%{}, %{})
    assert %{"embedded" => 0} = Job.perform(%{}, %{})
    assert %{"embedded" => 0} = Job.perform(%{}, %{})
    assert [[%{}], [%{}]] == queued()
    assert %{models: [%{embedded: 1, total: 2, failed: 1}]} = Vectors.status()
    assert {:ok, model} = Model.fetch("a", ["active"])
    refute Batch.ready?(model)
    put(scope, "later")
    assert {:ok, 1} = Batch.run(model, 1)
    assert {:ok, 0} = Batch.run(model, 1)
    assert {:ok, _} = Vectors.stage("b")
    assert {:ok, _} = Vectors.reembed("b")
    assert %{embedded: 3, failed: 0} = Batch.counts("b", false)
    Process.delete(:reject)
    assert Batch.retry_failed("a") == 1
    assert {:ok, _} = Vectors.reembed("a")
    assert Batch.ready?(model)
    assert %{embedded: 3, failed: 0} = Batch.counts("a", false)
  end

  test "a prolonged provider outage consumes no input retries", %{scope: scope} do
    put(scope, "first")
    put(scope, "second")
    Process.put(:offline, true)

    for _ <- 1..5 do
      assert_raise RuntimeError, "Embedding provider unavailable", fn -> Job.perform(%{}, %{}) end
    end

    assert [] == Repo.query!("SELECT attempts FROM search_embedding_failures").rows
    Process.delete(:offline)
    assert %{"embedded" => 2} = Job.perform(%{}, %{})
  end
end
