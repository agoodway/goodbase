defmodule GoodBase.Search.MembershipTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Repo, Search, TestEnv}
  alias GoodBase.Search.Indexing.{Extract, Pipeline, Store, Target}
  alias GoodBase.Search.Maintenance

  defmodule Tag do
    use Ecto.Schema

    schema "search_mt_tags" do
      field :name, :string, source: :label
    end
  end

  defmodule Article do
    use Ecto.Schema

    schema "search_mt_articles" do
      field :title, :string
      field :visible, :boolean

      many_to_many :tags, Tag,
        join_through: "search_mt_links",
        join_keys: [article: :id, tag: :id]
    end
  end

  defmodule Tagged do
    use GoodBase.Search.Resource, schema: Article, name: :mt_tagged
    field :title
    field :tag, source: [:tags, :name]

    index do
      depends_on(:tags)
      retrieval(true)
    end

    def query(_), do: from(a in Article, where: a.visible)
  end

  defmodule Eventual do
    use GoodBase.Search.Resource, schema: Article, name: :mt_eventual
    field :title
    field :tag, source: [:tags, :name]

    index do
      depends_on(:tags)
      freshness(:eventual)
      retrieval(true)
    end

    def query(scope), do: Tagged.query(scope)
  end

  setup do
    Sandbox.mode(Repo, :auto)

    on_exit(fn ->
      Sandbox.mode(Repo, :auto)
      cleanup()
      Sandbox.mode(Repo, :manual)
    end)

    cleanup()

    Repo.query!(
      "CREATE TABLE search_mt_articles(id bigint PRIMARY KEY, title text, visible boolean DEFAULT true)"
    )

    Repo.query!("CREATE TABLE search_mt_tags(id bigint PRIMARY KEY, label text, views int)")

    Repo.query!(
      "CREATE TABLE search_mt_links(article bigint, tag bigint, PRIMARY KEY(article, tag))"
    )

    Repo.query!("CREATE INDEX ON search_mt_links(tag, article)")

    Repo.query!(
      "INSERT INTO search_mt_articles SELECT i, 'article' FROM generate_series(1, 104) i"
    )

    Repo.query!("INSERT INTO search_mt_tags VALUES (1, 'original'), (2, 'other')")
    Repo.query!("INSERT INTO search_mt_links SELECT i, 1 FROM generate_series(1, 5) i")

    for module <- [Tagged, Eventual],
        sql <- Maintenance.tracking_sql(module).up,
        do: Repo.query!(sql)

    :ok
  end

  defp cleanup do
    if Repo.query!("SELECT to_regclass('search_mt_links')").rows != [[nil]] do
      for module <- [Tagged, Eventual],
          sql <- Maintenance.tracking_sql(module).down,
          do: Repo.query!(sql)
    end

    Repo.query!("DROP TABLE IF EXISTS search_mt_articles, search_mt_tags, search_mt_links")

    for table <- ~w(search_documents search_dependency_fanouts search_backfills) do
      Repo.query!("DELETE FROM #{table} WHERE resource IN ('mt_tagged','mt_eventual')")
    end

    Repo.query!(
      "DELETE FROM search_dependency_epochs WHERE split_part(key, ':', 1) IN ('mt_tagged','mt_eventual')"
    )
  end

  defp ids(word, module \\ Tagged) do
    Search.retrieve!(%{}, word, resource: module, limit: 30) |> Enum.map(& &1.id)
  end

  defp pause(id) do
    Store.request("mt_tagged", nil, id, false, false)
    parent = self()

    task =
      Task.async(fn ->
        [claim] = Store.claim(["mt_tagged"], 1, 300)
        extraction = Extract.run(Target.new!(Tagged), claim)
        send(parent, {:paused, claim.source_id})

        receive do
          :resume -> Store.publish(claim, {:unchanged, extraction})
        end
      end)

    assert_receive {:paused, ^id}, 5000
    task
  end

  defp resume(task) do
    send(task.pid, :resume)
    Task.await(task)
  end

  test "committed tag and membership changes fence paused workers before enumeration" do
    targets = Enum.map([Tagged, Eventual], &Target.new!/1)
    for module <- [Tagged, Eventual], do: Maintenance.reindex(module)
    Pipeline.drain(targets)
    TestEnv.put_env_on_exit(:goodbase_search, Search.Indexing, batch_size: 3)
    assert Enum.sort(ids("original")) == ~w(1 2 3 4 5)
    Repo.query!("UPDATE search_mt_tags SET views = 1")
    assert Maintenance.status(Tagged).fanouts.pending == 0

    worker = pause("1")
    Repo.query!("UPDATE search_mt_tags SET label = 'revised' WHERE id = 1")
    assert ids("original") == []
    assert "1" in ids("original", Eventual)
    assert resume(worker) == :stale
    assert %{published: 3} = Pipeline.drain_once([hd(targets)])
    assert Maintenance.status(Tagged).fanouts.pending > 0
    assert Enum.sort(ids("revised")) == ~w(1 2 3)
    assert ids("original") == []

    Pipeline.drain(targets)
    assert Maintenance.status(Tagged).fanouts.pending == 0
    assert Enum.sort(ids("revised")) == ~w(1 2 3 4 5)

    worker = pause("103")
    Repo.query!("UPDATE search_mt_links SET article = 103 WHERE article = 1")
    refute "1" in ids("revised")
    assert resume(worker) == :stale
    Pipeline.drain(targets)
    assert "103" in ids("revised")

    worker = pause("103")
    Repo.query!("DELETE FROM search_mt_links WHERE article IN (103, 2)")
    refute "2" in ids("revised")
    assert resume(worker) == :stale
    Repo.query!("UPDATE search_mt_articles SET visible = false WHERE id = 103")
    Repo.query!("DELETE FROM search_mt_articles WHERE id = 2")
    remaining = ids("revised", Eventual)
    refute "2" in remaining or "103" in remaining
    Pipeline.drain(targets)

    worker = pause("104")
    Repo.query!("INSERT INTO search_mt_links VALUES (104, 2)")
    assert resume(worker) == :stale
    Pipeline.drain(targets)
    assert ids("other") == ["104"]
    worker = pause("104")

    Repo.transaction(fn ->
      Repo.query!("UPDATE search_mt_links SET tag = 1 WHERE article = 104")
      Repo.rollback(:undo)
    end)

    assert resume(worker) == :published
    assert ids("other") == ["104"]
  end

  test "the drain recovers expired work before publication and never replays a committed swap" do
    target = Target.new!(Tagged)
    Repo.query!("UPDATE search_mt_articles SET title = 'before' WHERE id = 104")
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        [claim] = Store.claim([target.key], 1, 300)
        extraction = Extract.run(target, claim)
        version = Store.insert_version(claim, extraction)
        send(parent, {:built, claim, version})
        exit(:kill)
      end)

    assert_receive {:built, claim, version}, 5000
    assert_receive {:DOWN, ^ref, :process, ^pid, :kill}
    assert Pipeline.drain([target]) == %{}

    Repo.query!(
      "UPDATE search_documents SET due_at = now(), lease_expires_at = now() WHERE id = $1",
      [claim.id]
    )

    {pid, ref} =
      spawn_monitor(fn ->
        send(parent, {:drained, Pipeline.drain_once([target])})
        exit(:kill)
      end)

    assert_receive {:drained, %{published: 1}}, 5000
    assert_receive {:DOWN, ^ref, :process, ^pid, :kill}
    assert Pipeline.drain([target]) == %{}
    assert Pipeline.process(target, claim) == :superseded
    assert ids("before") == ["104"]

    assert [[active, 1, 1]] =
             Repo.query!(
               "SELECT active_version_id, requested_generation, satisfied_generation FROM search_documents WHERE id = $1",
               [claim.id]
             ).rows

    refute active == version

    Repo.query!("INSERT INTO search_mt_links VALUES (104, 2)")
    [lost] = Store.claim_fanouts([target.key], 1, 300)
    Repo.query!("UPDATE search_mt_links SET tag = 1 WHERE article = 104")

    Repo.query!(
      "UPDATE search_dependency_fanouts SET due_at = now(), lease_expires_at = now() WHERE id = $1",
      [lost.id]
    )

    assert %{published: 1} = Pipeline.drain([target])
    assert ids("original") == ["104"]
    assert ids("other") == []
  end

  @tag :capture_log
  test "killing a backfill inside its second batch preserves the cursor and intervening writes" do
    assert {:ok, %{finished: false}} = Maintenance.reindex(Tagged, batch_size: 3, max_batches: 1)

    {:ok, _} =
      Repo.transaction(fn ->
        Store.request("mt_tagged", nil, "5", false, false)
        {pid, ref} = spawn_monitor(fn -> Maintenance.reindex(Tagged, batch_size: 3) end)
        assert blocked_by_writer?(1000)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5000
      end)

    assert Maintenance.status(Tagged).backfill.cursor == "3"
    refute Store.document("mt_tagged", nil, "4")
    Repo.query!("UPDATE search_mt_articles SET title = 'corrected' WHERE id = 1")
    Repo.query!("DELETE FROM search_mt_articles WHERE id = 2")
    Repo.query!("INSERT INTO search_mt_articles VALUES (0, 'added')")
    assert {:ok, %{finished: true}} = Maintenance.reindex(Tagged, batch_size: 100)
    Pipeline.drain([Target.new!(Tagged)])
    assert ids("corrected") == ["1"]
    assert ids("added") == ["0"]
    assert %{deleted: true, requested: n, satisfied: n} = Store.document("mt_tagged", nil, "2")
    assert %{requested: 1, satisfied: 1} = Store.document("mt_tagged", nil, "3")
  end

  test "a committed invalidation racing the publication check wins" do
    Repo.query!("UPDATE search_mt_articles SET title = 'edited' WHERE id = 1")
    target = Target.new!(Tagged)
    [claim] = Store.claim([target.key], 1, 300)
    extraction = Extract.run(target, claim)
    version = Store.insert_version(claim, extraction)

    {:ok, publisher} =
      Repo.transaction(fn ->
        Repo.query!("UPDATE search_mt_tags SET label = 'new' WHERE id = 1")
        parent = self()

        task =
          Task.async(fn ->
            send(parent, :publishing)
            Store.publish(claim, {:version, version, extraction})
          end)

        assert_receive :publishing, 5000
        assert blocked_by_writer?(1000)
        task
      end)

    assert Task.await(publisher) == :stale
    assert ids("original") == []
  end

  defp blocked_by_writer?(0), do: false

  defp blocked_by_writer?(n) do
    case Repo.query!(
           "SELECT 1 FROM pg_stat_activity WHERE pg_backend_pid() = ANY(pg_blocking_pids(pid))"
         ).rows do
      [] -> blocked_by_writer?(n - 1)
      _ -> true
    end
  end
end
