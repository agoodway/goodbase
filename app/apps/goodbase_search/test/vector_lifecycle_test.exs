defmodule GoodBase.Search.VectorLifecycleTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Repo, TestEnv}
  alias GoodBase.Search.{Operations, Vectors}

  if System.get_env("SEARCH_VECTOR_TEST") != "1",
    do: @moduletag(skip: "requires priv/vector_migrations")

  defmodule Docs do
    use GoodBase.Search.Collection, name: :lifecycle_docs, sync: :sync

    retrieval do
      embeddings(true)
      external_embedding(true)
    end

    def authorized?(_), do: true
    def can_write?(_, _), do: true
  end

  defmodule Provider do
    @behaviour Torus.Embedding
    def embedding_model(opts), do: opts[:model]

    def generate(["configuration check"], _) do
      if callback = Process.get(:probe), do: callback.()
      [Pgvector.new([1.0, 0.0])]
    end
  end

  @ids ~w(lifecycle_a lifecycle_b)
  @resources ~w(lifecycle_docs lifecycle_keyword)

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    assert %{models: []} = Vectors.status()

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!("DELETE FROM search_embedding_models WHERE id=ANY($1)", [@ids])
        Repo.query!("DELETE FROM search_documents WHERE resource=ANY($1)", [@resources])
        Repo.query!("DELETE FROM search_dependency_epochs WHERE key='lifecycle_docs:owner:1'")
        Repo.query!("DELETE FROM search_embedding_changes WHERE resource=ANY($1)", [@resources])
      end)
    end)

    models =
      for id <- @ids,
          into: %{},
          do: {id, [provider: Provider, model: id, dimensions: 2, cutoff: 1.0]}

    TestEnv.put_env_on_exit(:goodbase_search, :collections, [Docs])
    TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, models)
    for id <- @ids, do: assert({:ok, _} = Vectors.stage(id))
    assert {:ok, _} = Vectors.activate("lifecycle_a", evaluated: true)
    %{supervisor: start_supervised!(Task.Supervisor)}
  end

  test "a pending request on another connection fences promotion even before commit", ctx do
    task = pause_probe(ctx, &activate/0)

    assert {:error, :discard} =
             Repo.transaction(fn ->
               request("lifecycle_docs")
               assert {:error, :checkpoint_changed} = resume(task)
               Repo.rollback(:discard)
             end)

    assert %{active: "lifecycle_a"} = Vectors.status()
    assert {:ok, %{active: "lifecycle_b"}} = activate()
  end

  test "epochs and new pending identities invalidate verification, keyword writes do not", ctx do
    task = pause_probe(ctx, &activate/0)

    Repo.query!(
      "INSERT INTO search_dependency_epochs(key,epoch) VALUES ('lifecycle_docs:owner:1',1)"
    )

    assert {:error, :checkpoint_changed} = resume(task)

    task = pause_probe(ctx, &activate/0)
    request("lifecycle_docs")
    assert {:error, :checkpoint_changed} = resume(task)
    assert {:error, :not_ready} = activate()
    Repo.query!("DELETE FROM search_documents WHERE resource='lifecycle_docs'")

    task = pause_probe(ctx, &activate/0)
    request("lifecycle_keyword")
    request("lifecycle_keyword")
    assert {:ok, %{active: "lifecycle_b"}} = resume(task)
  end

  test "deletion rechecks a preview against a concurrent writer and cutover", ctx do
    TestEnv.put_env_on_exit(:goodbase_search, :retention, seconds: 1, protected_versions: [])

    Repo.query!(
      "INSERT INTO search_embedding_changes(resource,recorded_at) SELECT 'lifecycle_docs', now()-interval '1 day' FROM generate_series(1,3)"
    )

    assert {:ok, %{changes: [_, _] = ids}} = Operations.prune(Docs, vectors: true)

    assert {:error, :discard} =
             Repo.transaction(fn ->
               request("lifecycle_docs")

               task =
                 Task.Supervisor.async(ctx.supervisor, fn ->
                   :ok = Sandbox.checkout(Repo, sandbox: false)
                   Operations.prune(Docs, vectors: true, delete: true)
                 end)

               assert {:error, :checkpoint_changed} = Task.await(task)
               Repo.rollback(:discard)
             end)

    assert {:ok, %{changes: ^ids}} = Operations.prune(Docs, vectors: true)
    assert {:ok, _} = activate()
    assert {:error, :rollback_protected} = Operations.prune(Docs, vectors: true, delete: true)
  end

  test "a retired model without a deadline blocks both prune modes with providers disabled" do
    assert {:ok, _} = activate()

    assert %{num_rows: 1} =
             Repo.query!(
               "UPDATE search_embedding_models SET protected_until=NULL WHERE id='lifecycle_a' AND state='retired'"
             )

    TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, %{})
    TestEnv.put_env_on_exit(:goodbase_search, :retention, seconds: 1, protected_versions: [])
    assert {:error, :rollback_protected} = Operations.prune(Docs, delete: true)
    assert {:error, :rollback_protected} = Operations.prune(Docs, vectors: true, delete: true)
  end

  test "cancelling a failed recovery preserves the deadline and defeats an in-flight retry",
       ctx do
    assert {:ok, %{models: [%{protected_until: deadline}, _]}} = activate()
    Process.put(:probe, fn -> raise "outage" end)
    assert {:error, :embedding_provider_unavailable} = Vectors.rollback("lifecycle_a")
    assert {:error, :invalid_state} = Vectors.cancel("lifecycle_b")

    task = pause_probe(ctx, fn -> Vectors.rollback("lifecycle_a") end)

    assert {:ok,
            %{active: "lifecycle_b", models: [%{state: :retired, protected_until: ^deadline}, _]}} =
             Operations.model(:cancel, "lifecycle_a")

    assert {:ok, true} = Repo.transaction(&Vectors.protected?/0)
    assert {:error, :embedding_provider_unavailable} = Vectors.rollback("lifecycle_a")
    assert {:error, :invalid_state} = resume(task)

    Repo.query!(
      "UPDATE search_embedding_models SET protected_until=clock_timestamp()-interval '1 second' WHERE id='lifecycle_a'"
    )

    assert {:ok, true} = Repo.transaction(&Vectors.protected?/0)
    TestEnv.put_env_on_exit(:goodbase_search, :retention, seconds: 1, protected_versions: [])
    assert {:error, :rollback_protected} = Operations.prune(Docs, vectors: true, delete: true)
    TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, %{})
    assert {:ok, %{active: "lifecycle_b"}} = Operations.model(:cancel, "lifecycle_a")
    assert {:ok, false} = Repo.transaction(&Vectors.protected?/0)
  end

  defp activate, do: Vectors.activate("lifecycle_b", evaluated: true)

  defp request(resource) do
    Repo.query!("SELECT goodbase_search_request($1,NULL,'1',false,false)", [resource])
  end

  defp pause_probe(ctx, action) do
    parent = self()

    task =
      Task.Supervisor.async(ctx.supervisor, fn ->
        :ok = Sandbox.checkout(Repo, sandbox: false)

        Process.put(:probe, fn ->
          send(parent, {:probe, self(), backend()})

          receive do
            :resume -> :ok
          after
            5_000 -> raise "verification timed out"
          end
        end)

        action.()
      end)

    pid = task.pid
    assert_receive {:probe, ^pid, connection}, 5_000
    refute connection == backend()
    task
  end

  defp backend, do: Repo.query!("SELECT pg_backend_pid()").rows

  defp resume(task) do
    send(task.pid, :resume)
    Task.await(task)
  end
end
