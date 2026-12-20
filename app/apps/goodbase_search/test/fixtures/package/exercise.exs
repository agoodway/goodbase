defmodule SearchProof.Docs do
  @moduledoc false
  use GoodBase.Search.Collection, name: :proof_docs

  retrieval do
    embeddings(true)
  end

  def authorized?(_), do: true
  def can_write?(_, _), do: true
end

defmodule SearchProof.Original do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:external_id, :string, []}
  schema "search_collection_originals" do
    field :account_id, :binary_id
    field :title, :string
    field :collection, :string
  end
end

defmodule SearchProof.Pages do
  @moduledoc false
  use GoodBase.Search.Resource, schema: SearchProof.Original, name: :proof_pages
  import Ecto.Query

  field :title

  display do
    title(:title)
  end

  expose do
    command_palette(true)
  end

  def query(%{account: %{id: id}}),
    do:
      from(p in SearchProof.Original, where: p.account_id == ^id and p.collection == "proof_docs")

  def path(page), do: "/docs/#{page.external_id}"
end

defmodule SearchProof.Exercise do
  @moduledoc false
  alias GoodBase.{Repo, Search, Workloads}
  alias GoodBase.Search.{Indexed, Indexing, Maintenance, Vectors}
  alias GoodBase.SearchWeb.Palette
  alias GoodBaseWeb.CommandPalette.Context
  alias PgFlow.WorkerSupervisor
  alias SearchProof.{Docs, Pages}

  def run(restart) do
    # Test config installs Sandbox after host configuration. Real jobs need independent connections.
    :ok = Supervisor.terminate_child(GoodBase.Supervisor, Repo)
    config = Application.fetch_env!(:goodbase, Repo)
    Application.put_env(:goodbase, Repo, Keyword.put(config, :pool, DBConnection.ConnectionPool))
    {:ok, _} = Supervisor.restart_child(GoodBase.Supervisor, Repo)

    dir = Application.app_dir(:goodbase_search, "priv/vector_migrations")
    [_ | _] = Ecto.Migrator.run(Repo, dir, :up, all: true, log: false)
    [] = Ecto.Migrator.run(Repo, dir, :up, all: true, log: false)
    Application.put_env(:goodbase_search, :collections, [Docs])
    Application.put_env(:goodbase_search, :resources, [Pages])
    Application.put_env(:goodbase_search, Indexing, drain_interval: 100)
    Application.put_env(:goodbase, PgFlow, false)
    select("goodbase_search:drain")
    restart.()
    %{worker: :disabled} = :sys.get_state(Indexing.Drainer)
    scope = %{account: %{id: Ecto.UUID.generate()}}
    Search.index!(scope, Docs, %{id: "guide", title: "Refunds", content: "Refund policy"})
    hits(scope)
    {:ok, %{finished: true}} = Maintenance.rebuild(Docs)
    hits(scope)

    [%{navigate: "/docs/guide"}] =
      Palette.search("Refunds", %Context{scope: scope, account: scope.account})

    {:ok, _} = Vectors.stage("local")
    {:ok, _} = Vectors.reembed("local")
    {:ok, %{active: "local"}} = Vectors.activate("local", evaluated: true)
    {:ok, "Refunds", inputs} = Indexed.prepare(scope, "Refunds", resources: [Docs])
    {:ok, [%{id: "guide"}], _} = Vectors.retrieve(scope, inputs, "Refunds", :semantic, 1)

    select("goodbase_search:drain,goodbase_search:vectors")
    SearchProof.enable_flow()

    SearchProof.executor(fn ->
      restart.()
      true = Indexing.Drainer.running?()
      %{worker: {:ok, worker}} = :sys.get_state(Indexing.Drainer)
      ^worker = WorkerSupervisor.find_worker(Indexing.Job)
      load!()
    end)

    Application.delete_env(:goodbase_search, :collections)
    Application.delete_env(:goodbase_search, :resources)
    select("none")
    restart.()
    false = Indexing.Drainer.running?()
    for job <- [Indexing.Job, Vectors.Job], do: denied!(job)
  end

  defp denied!(job) do
    job.execute_authorized(%{}, %{})
    raise "deselected Search job executed"
  rescue
    error in RuntimeError -> "PgFlow plugin authority unavailable" = error.message
  end

  defp select(selector),
    do: Workloads.commit!(Workloads.select!(Workloads.Catalog.list(), selector))

  defp hits(scope) do
    wait(fn ->
      match?(
        %{results: [%{id: "guide"}]},
        Search.search!(scope, "refund", mode: :indexed, resource: Docs)
      )
    end)
  end

  defp enqueue do
    for _ <- 1..6, do: {:ok, _} = PgFlow.enqueue(Vectors.Job, %{})
  end

  defp load! do
    {:ok, :ok} =
      Repo.transaction(fn ->
        Repo.query!("LOCK TABLE search_embedding_models IN ACCESS EXCLUSIVE MODE")

        Task.async(&enqueue/0)
        |> Task.await()

        wait(fn ->
          match?(%{active: 2, max_concurrency: 2}, WorkerSupervisor.check_worker(Vectors.Job))
        end)
      end)

    wait(fn ->
      Repo.query!(
        "SELECT count(*) FROM pgflow.runs WHERE flow_slug='goodbase_search_embed' AND status='completed'"
      ).rows == [[6]]
    end)
  end

  defp wait(fun) do
    true =
      Enum.any?(1..400, fn _ ->
        Process.sleep(25)
        fun.()
      end)

    :ok
  end
end
