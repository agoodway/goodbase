defmodule GoodBase.Search.IndexingTest do
  # Real commits on separate connections: triggers, leases and SKIP LOCKED
  # behave as in production, so these tests leave the SQL sandbox.
  use ExUnit.Case, async: false
  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Repo, Search, TestEnv}
  alias GoodBase.Search.Indexing.{Drainer, Extract, Pipeline, Store, Target}
  alias GoodBase.Search.Maintenance
  alias Mix.Tasks.Goodbase.Search.Gen.Migration, as: GenMigration
  alias PgFlow.Worker.Bootstrap

  defmodule Author do
    use Ecto.Schema

    schema "search_it_authors" do
      field :name, :string
      belongs_to :mentor, __MODULE__
    end
  end

  defmodule Comment do
    use Ecto.Schema

    schema "search_it_comments" do
      field :article_id, :integer
      field :body, :string
    end
  end

  defmodule Summary do
    use Ecto.Schema

    schema "search_it_summaries" do
      field :article_id, :integer
      field :text, :string
    end
  end

  defmodule Article do
    use Ecto.Schema

    schema "search_it_articles" do
      field :account_id, Ecto.UUID
      field :title, :string
      field :body, :string
      field :status, :string
      field :last_viewed_at, :utc_datetime_usec
      belongs_to :author, Author
      has_many :comments, Comment
      has_one :summary, Summary
    end
  end

  defmodule Articles do
    use GoodBase.Search.Resource, schema: Article
    field :title, weight: :high
    field :body
    field :author_name, source: [:author, :name], weight: :low
    filter(:status, :enum, values: [:published, :draft])
    metadata(:status, :string)

    index do
      metadata([:status])
      depends_on(:author, fields: [:name])
      retrieval(true)
      chunk_by(:markdown)
    end

    expose do
      api(true)
      global_search(true)
    end

    def query(scope),
      do: from(a in Article, where: a.account_id == ^scope.account.id and a.status != "secret")
  end

  defmodule EventualArticles do
    use GoodBase.Search.Resource, schema: Article, name: :eventual_articles
    field :title, weight: :high
    field :author_name, source: [:author, :name], weight: :low

    index do
      freshness(:eventual)
      depends_on(:author, fields: [:name])
    end

    def query(scope), do: Articles.query(scope)
  end

  defmodule ScheduledArticles do
    use GoodBase.Search.Resource, schema: Article, name: :scheduled_articles
    field :title

    index do
      track(:scheduled)
      freshness(:eventual)
      retrieval(true)
    end

    def query(scope), do: Articles.query(scope)
  end

  defmodule ExplicitArticles do
    use GoodBase.Search.Resource, schema: Article, name: :explicit_articles
    field :title
    field :body
    index(do: track(:explicit))
    def query(scope), do: Articles.query(scope)
  end

  defmodule Mentored do
    use GoodBase.Search.Resource, schema: Article
    field :title
    field :mentor_name, source: [:author, :mentor, :name]
    index(do: track(:explicit))
    def query(scope), do: Articles.query(scope)
  end

  defmodule SyncArticles do
    use GoodBase.Search.Resource, schema: Article, name: :sync_articles
    field :title

    index do
      track(:explicit)
      sync(:sync)
    end

    def query(scope), do: Articles.query(scope)
  end

  defmodule ManualArticles do
    use GoodBase.Search.Resource, schema: Article, name: :manual_articles
    field :title

    index do
      track(:explicit)
      sync(:manual)
      content(&content/1)
    end

    defp content(%{status: "broken", body: body}), do: raise("invalid content: #{body}")
    defp content(record), do: record.title
    def query(scope), do: Articles.query(scope)
  end

  defmodule Passages do
    use GoodBase.Search.Resource, schema: Article
    field :title

    index do
      retrieval(true)
      retrieval_content(& &1.body)
    end

    def query(scope), do: Articles.query(scope)
  end

  defmodule EventualDocs do
    use GoodBase.Search.Collection, name: :search_it_eventual, freshness: :eventual
    def authorized?(scope), do: scope.role == :writer
    def can_write?(scope, _), do: authorized?(scope)
  end

  defmodule Commented do
    use GoodBase.Search.Resource, schema: Article, name: :commented
    field :title

    index do
      preload([:comments])
      content(&content/1)
      watch([:title])
      depends_on(:comments, fields: [:body])
    end

    defp content(article), do: Enum.map_join(article.comments, "\n", & &1.body)
    def query(scope), do: Articles.query(scope)
  end

  defmodule Summarized do
    use GoodBase.Search.Resource, schema: Article, name: :summarized
    field :title

    index do
      preload([:summary])
      content(&content/1)
      watch([:title])
      depends_on(:summary, fields: [:text])
    end

    defp content(%{summary: %{text: text}}), do: text
    defp content(_), do: ""
    def query(scope), do: Articles.query(scope)
  end

  defmodule Plain do
    use GoodBase.Search.Resource, schema: Article, name: :plain
    field :title
    def query(scope), do: Articles.query(scope)
  end

  defmodule Docs do
    use GoodBase.Search.Collection, name: :search_it_docs

    retrieval do
      chunk_by(:markdown)
      strategy(:keyword)
    end

    expose do
      global_search(true)
    end

    metadata([:url])

    def authorized?(scope), do: scope.role in [:reader, :writer]
    def can_write?(scope, _action), do: scope.role == :writer
  end

  @automatic [Articles, EventualArticles, Commented, Summarized]
  @modules @automatic ++
             [Mentored, ScheduledArticles] ++
             [ExplicitArticles, SyncArticles, ManualArticles, Docs, EventualDocs, Passages]
  @keys Enum.map(@modules, &Target.new!(&1).key)

  setup do
    Sandbox.mode(Repo, :auto)
    cleanup()

    Repo.query!(
      "CREATE TABLE search_it_authors (id bigserial PRIMARY KEY, name text, mentor_id bigint)"
    )

    Repo.query!("""
    CREATE TABLE search_it_articles (
      id bigserial PRIMARY KEY, account_id uuid, title text, body text, status text,
      last_viewed_at timestamptz, author_id bigint REFERENCES search_it_authors)
    """)

    Repo.query!(
      "CREATE TABLE search_it_comments (id bigserial PRIMARY KEY, article_id bigint, body text)"
    )

    Repo.query!(
      "CREATE TABLE search_it_summaries (id bigserial PRIMARY KEY, article_id bigint, text text)"
    )

    for module <- @automatic, sql <- Maintenance.tracking_sql(module).up, do: Repo.query!(sql)

    on_exit(fn ->
      Sandbox.mode(Repo, :auto)
      cleanup()
      Sandbox.mode(Repo, :manual)
    end)

    a = %{account: %{id: Ecto.UUID.generate()}, role: :writer}
    b = %{account: %{id: Ecto.UUID.generate()}, role: :writer}
    %{a: a, b: b}
  end

  defp cleanup do
    if Repo.query!("SELECT to_regclass('search_it_articles') IS NOT NULL").rows == [[true]] do
      for module <- @automatic, sql <- Maintenance.tracking_sql(module).down, do: Repo.query!(sql)
    end

    Repo.query!(
      "DROP TABLE IF EXISTS search_it_summaries, search_it_comments, search_it_articles, search_it_authors"
    )

    Repo.query!("DELETE FROM search_documents WHERE resource = ANY($1)", [@keys])
    Repo.query!("DELETE FROM search_dependency_fanouts WHERE resource = ANY($1)", [@keys])

    Repo.query!("DELETE FROM search_dependency_epochs WHERE split_part(key, ':', 1) = ANY($1)", [
      @keys
    ])

    Repo.query!("DELETE FROM search_backfills WHERE resource = ANY($1)", [@keys])
    Repo.query!("DELETE FROM search_sweeps WHERE resource = ANY($1)", [@keys])
    Repo.query!("DELETE FROM search_tracking WHERE resource = ANY($1)", [@keys])

    Repo.query!(
      "DELETE FROM search_collection_originals WHERE collection IN ('search_it_docs', 'search_it_eventual')"
    )
  end

  def capture(_, measurements, metadata, pid),
    do: send(pid, {:measurement, measurements, metadata})

  defp targets, do: Enum.map(@modules, &Target.new!/1)
  defp drain, do: Pipeline.drain(targets())

  defp article(scope, attrs) do
    Repo.insert!(
      struct!(Article, Keyword.merge([account_id: scope.account.id, status: "published"], attrs))
    )
  end

  defp change!(record, attrs), do: record |> Ecto.Changeset.change(attrs) |> Repo.update!()

  defp doc(key, id) do
    case Repo.query!(
           """
           SELECT d.requested_generation, d.satisfied_generation, d.deleted, d.status,
             d.due_at IS NOT NULL, v.generation, v.title, d.account_id::text
           FROM search_documents d LEFT JOIN search_document_versions v ON v.id = d.active_version_id
           WHERE d.resource = $1 AND d.source_id = $2 ORDER BY d.deleted, d.id
           """,
           [key, to_string(id)]
         ).rows do
      [[requested, satisfied, deleted, status, due, version, title, account] | _] = rows ->
        %{
          requested: requested,
          satisfied: satisfied,
          deleted: deleted,
          status: status,
          due: due,
          version: version,
          title: title,
          account: account,
          rows: length(rows)
        }

      [] ->
        nil
    end
  end

  defp ids(scope, term, opts \\ [resource: Articles]) do
    {:ok, response} = Search.search(scope, term, [mode: :indexed] ++ opts)
    Enum.map(response.results, & &1.id)
  end

  defp claim(module, lease \\ 300) do
    target = Target.new!(module)
    [claim] = Store.claim([target.key], 10, lease)
    {target, claim}
  end

  defp build(target, claim) do
    case Extract.run(target, claim) do
      :deleted -> :deleted
      extraction -> {:version, Store.insert_version(claim, extraction), extraction}
    end
  end

  describe "setup validation" do
    test "rejects freshness promises that triggers cannot keep" do
      for {block, message} <- [
            {quote(do: sync(:sync)), ~r/asynchronously/},
            {quote(do: sync(:manual)), ~r/asynchronously/},
            {quote(do: track(:scheduled)), ~r/requires explicit freshness/},
            {quote do
               track(:scheduled)
               freshness(:eventual)
               sync(:manual)
             end, ~r/asynchronously/},
            {quote do
               preload(author: [:mentor])
               depends_on(:author, fields: [:name])
             end, ~r/cannot prove invalidation/},
            {quote(do: preload([:comments])), ~r/cannot prove invalidation/}
          ] do
        code =
          quote do
            defmodule unquote(
                        Module.concat(__MODULE__, "Bad#{System.unique_integer([:positive])}")
                      ) do
              use GoodBase.Search.Resource, schema: GoodBase.Search.IndexingTest.Article
              field :title
              index(do: unquote(block))
              def query(_), do: GoodBase.Search.IndexingTest.Article
            end
          end

        assert_raise ArgumentError, message, fn -> Code.eval_quoted(code) end
      end
    end

    test "sync, manual and direct installations run without a drainer" do
      TestEnv.put_env_on_exit(:goodbase_search, :resources, [SyncArticles, ManualArticles, Plain])
      TestEnv.put_env_on_exit(:goodbase_search, :collections, [])
      restart_search()
      refute Drainer.running?()
    end

    @tag :tmp_dir
    test "regenerated migrations install and remove record and dependency tracking", %{
      a: a,
      tmp_dir: path
    } do
      TestEnv.put_env_on_exit(:goodbase_search, :resources, [Articles, ExplicitArticles])
      for sql <- Maintenance.tracking_sql(Articles).down, do: Repo.query!(sql)
      shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(shell) end)
      for _ <- 1..2, do: GenMigration.run(["--path", path])
      author = Repo.insert!(%Author{name: "Alice"})

      migrations =
        for file <- File.ls!(path) do
          {version, _} = Integer.parse(file)
          [{module, _}] = Code.compile_file(file, path)
          {version, module}
        end

      try do
        assert [_, _] = Ecto.Migrator.run(Repo, migrations, :up, all: true, log: false)
        record = article(a, title: "Tracked", author_id: author.id)
        drain()
        assert ids(a, "alice") == [to_string(record.id)]
        assert Maintenance.status(ExplicitArticles).ready == 0
        change!(author, name: "Bob")
        assert ids(a, "alice") == []
        drain()
        assert ids(a, "bob") == [to_string(record.id)]
      after
        Ecto.Migrator.run(Repo, migrations, :down, all: true, log: false)
      end

      article(a, title: "Untracked")
      change!(author, name: "Carol")
      assert Maintenance.status(Articles).pending == 0
      assert ids(a, "bob") != []
    end

    test "check reports missing and outdated tracking" do
      assert {:ok, _} = Maintenance.check([Articles])

      Repo.query!("UPDATE search_tracking SET signature = 'old' WHERE resource = 'articles'")
      assert {:error, [{:outdated_tracking, "articles"} | _]} = Maintenance.check([Articles])

      for sql <- Maintenance.tracking_sql(Articles).down, do: Repo.query!(sql)
      assert {:error, [{:missing_tracking, "articles"} | _]} = Maintenance.check([Articles])
    end
  end

  describe "explicit transactional indexing" do
    test "rollback discards the request; commit publishes through the drain", %{a: a} do
      assert {:error, :rolled_back} =
               Repo.transact(fn ->
                 record = article(a, title: "Rolled back")
                 {:ok, _} = Search.index(ExplicitArticles, record)
                 {:error, :rolled_back}
               end)

      assert Repo.aggregate(
               from(d in "search_documents", where: d.resource == "explicit_articles"),
               :count
             ) == 0

      multi =
        Ecto.Multi.new()
        |> Ecto.Multi.insert(:article, %Article{
          account_id: a.account.id,
          title: "Kept",
          status: "published"
        })
        |> Ecto.Multi.run(:index, fn _, %{article: record} ->
          Search.index(ExplicitArticles, record)
        end)

      {:ok, %{article: record}} = Repo.transact(multi)
      assert Maintenance.status(ExplicitArticles).pending == 1
      assert ids(a, "kept", resource: ExplicitArticles) == []
      assert [%{id: id}] = Search.search!(a, "kept", resource: ExplicitArticles).results
      assert id == to_string(record.id)
      drain()
      assert ids(a, "kept", resource: ExplicitArticles) == [id]
    end

    test "sync publishes in the caller's transaction and rolls back with it", %{a: a} do
      Repo.transact(fn ->
        record = article(a, title: "Synchronous")
        {:ok, _} = Search.index(SyncArticles, record)
        assert %{satisfied: 1, status: "ready"} = doc("sync_articles", record.id)
        Repo.rollback(:undo)
      end)

      assert Repo.aggregate(
               from(d in "search_documents", where: d.resource == "sync_articles"),
               :count
             ) == 0

      record = article(a, title: "Synchronous")
      {:ok, _} = Search.index(SyncArticles, record)
      assert ids(a, "synchronous", resource: SyncArticles) == [to_string(record.id)]
      assert %{requested: 1, satisfied: 1, due: false} = doc("sync_articles", record.id)
      assert Pipeline.drain([Target.new!(SyncArticles)]) == %{}
    end

    test "an explicit sync call satisfies the trigger's generation only once", %{a: a} do
      {:ok, record} =
        Repo.transact(fn ->
          record = article(a, title: "Autosave")
          {:ok, _} = Search.index(Articles, record, sync: true)
          {:ok, record}
        end)

      assert %{requested: 1, satisfied: 1, due: false} = doc("articles", record.id)
      refute Map.has_key?(Pipeline.drain([Target.new!(Articles)]), :published)
      assert ids(a, "autosave") == [to_string(record.id)]
    end

    test "manual holds stay out of the drain until processed or released", %{a: a} do
      one = article(a, title: "Held one")
      two = article(a, title: "Held two")
      {:ok, _} = Search.index_many(ManualArticles, [one, two])
      drain()
      assert ids(a, "held", resource: ManualArticles) == []

      assert {:ok, %{published: 1}} = Search.Indexing.process(ManualArticles, [one.id])
      assert ids(a, "held", resource: ManualArticles) == [to_string(one.id)]

      assert {:ok, 1} = Search.Indexing.release(ManualArticles)
      assert length(ids(a, "held", resource: ManualArticles)) == 2
    end

    test "manual release covers account moves and reconciled deletions", %{a: a, b: b} do
      record = article(a, title: "Relocated")
      Search.index!(ManualArticles, record)
      assert {:ok, 1} = Search.Indexing.release(ManualArticles)
      moved = change!(record, account_id: b.account.id)
      Search.index!(ManualArticles, moved)
      assert {:ok, 2} = Search.Indexing.release(ManualArticles)
      assert ids(b, "relocated", resource: ManualArticles) == [to_string(record.id)]
      Repo.delete!(moved)
      assert {:ok, %{orphaned: 1}} = Maintenance.reconcile(ManualArticles)
      assert {:ok, 1} = Search.Indexing.release(ManualArticles)
      assert %{pending: 0, held: 0, deleted: 2} = Maintenance.status(ManualArticles)
    end

    test "synchronous account moves finish both identities inline", %{a: a, b: b} do
      record = article(a, title: "Relocated")
      Search.index!(SyncArticles, record)
      Search.index!(SyncArticles, change!(record, account_id: b.account.id))
      assert %{pending: 0, ready: 1, deleted: 1} = Maintenance.status(SyncArticles)
      assert ids(b, "relocated", resource: SyncArticles) == [to_string(record.id)]
    end

    @tag :capture_log
    test "manual batches move past a failed record without retaining the exception text", %{a: a} do
      TestEnv.put_env_on_exit(:goodbase_search, Search.Indexing, batch_size: 1)
      bad = article(a, title: "First", status: "broken", body: "draft source")
      good = article(a, title: "Second")
      Search.index_many!(ManualArticles, [bad, good])
      assert {:ok, %{failed: 1, published: 1}} = Search.Indexing.process(ManualArticles)
      assert ids(a, "second", resource: ManualArticles) == [to_string(good.id)]

      assert [["RuntimeError"]] =
               Repo.query!(
                 "SELECT last_error FROM search_documents WHERE resource = 'manual_articles' AND held"
               ).rows

      change!(bad, status: "published")
      assert {:ok, 1} = Search.Indexing.release(ManualArticles)
      assert ids(a, "first", resource: ManualArticles) == [to_string(bad.id)]
    end
  end

  describe "generations and leases" do
    test "coalesces autosaves, survives a paused worker and keeps the newest version", %{a: a} do
      record = article(a, title: "Version forty")
      drain()
      assert %{requested: 1, satisfied: 1} = doc("articles", record.id)

      record = change!(record, title: "Version forty one")
      {target, paused} = claim(Articles)
      built = build(target, paused)

      record = Enum.reduce(42..44, record, &change!(&2, title: "Version forty #{&1}"))

      Repo.transaction(fn ->
        change!(record, title: "Rolled back edit")
        Repo.rollback(:undo)
      end)

      assert %{requested: 5, satisfied: 1, rows: 1} = doc("articles", record.id)
      assert ids(a, "forty") == []
      assert [_] = ids(a, "forty", resource: EventualArticles)

      drain()
      assert %{satisfied: 5, title: "Version forty 44"} = doc("articles", record.id)

      change!(record, title: "Version forty five")
      assert Store.publish(paused, built) == :superseded
      assert %{requested: 6, satisfied: 5, due: true, version: 5} = doc("articles", record.id)

      drain()
      assert %{satisfied: 6, title: "Version forty five"} = doc("articles", record.id)
    end

    test "metadata-free columns do not create work", %{a: a} do
      record = article(a, title: "Quiet")
      drain()
      change!(record, last_viewed_at: DateTime.utc_now())
      assert Maintenance.status(Articles).pending == 0
      assert ids(a, "quiet") == [to_string(record.id)]
    end

    test "a stale worker cannot revive a deleted or moved identity", %{a: a, b: b} do
      gone = article(a, title: "Deleted soon")
      moved = article(a, title: "Moving soon")
      drain()

      change!(gone, title: "Deleted soon two")
      change!(moved, title: "Moving soon two")
      target = Target.new!(Articles)
      claims = Store.claim([target.key], 10, 300)
      built = Enum.map(claims, &{&1, build(target, &1)})

      Repo.delete!(gone)
      change!(moved, account_id: b.account.id)

      for {claim, outcome} <- built, do: assert(Store.publish(claim, outcome) == :superseded)
      drain()

      assert %{deleted: true, version: nil} = doc("articles", gone.id)
      assert ids(a, "soon") == []
      assert ids(b, "soon") == [to_string(moved.id)]

      recreated = article(a, title: "Deleted soon again") |> Map.put(:id, gone.id)

      Repo.query!("UPDATE search_it_articles SET id = $1 WHERE title = 'Deleted soon again'", [
        gone.id
      ])

      drain()
      assert %{deleted: false, requested: requested} = doc("articles", recreated.id)
      assert requested > 3
      assert ids(a, "again") == [to_string(gone.id)]
    end

    test "direct SQL without notifications is drained; expired leases are reclaimed", %{a: a} do
      account = a.account.id

      Repo.query!(
        "INSERT INTO search_it_articles (account_id, title, status) VALUES ($1::uuid, 'Raw insert', 'published')",
        [Ecto.UUID.dump!(account)]
      )

      [[id]] = Repo.query!("SELECT id FROM search_it_articles").rows

      {_target, _lost} = claim(Articles, 1)
      assert Pipeline.drain([Target.new!(Articles)]) == %{}
      Process.sleep(1_100)

      assert %{published: 1} = Pipeline.drain([Target.new!(Articles)])
      assert ids(a, "raw") == [to_string(id)]
    end

    test "a resumed claimant cannot clear work after takeover", %{a: a} do
      record = article(a, title: "Takeover")
      {target, paused} = claim(Articles, 1)
      built = build(target, paused)
      Process.sleep(1_100)

      assert %{published: 1} = Pipeline.drain([target])
      change!(record, title: "Takeover newer")

      assert Store.publish(paused, built) == :superseded
      Store.fail(paused, "boom", 1)

      assert %{requested: 2, satisfied: 1, due: true, status: "pending"} =
               doc("articles", record.id)

      drain()
      assert Pipeline.process(target, paused) == :superseded
      assert %{requested: 2, satisfied: 2, title: "Takeover newer"} = doc("articles", record.id)
    end

    test "a killed claimant's committed lease is taken over only after expiry", %{a: a} do
      record = article(a, title: "Orphaned lease")
      target = Target.new!(Articles)
      parent = self()

      claimant =
        spawn(fn ->
          [claim] = Store.claim([target.key], 10, 2)
          send(parent, {:claimed, claim})
          Process.sleep(:infinity)
        end)

      assert_receive {:claimed, lost}, 5_000
      ref = Process.monitor(claimant)
      Process.exit(claimant, :kill)
      assert_receive {:DOWN, ^ref, :process, ^claimant, :killed}

      assert Pipeline.drain([target]) == %{}
      assert %{satisfied: 0} = doc("articles", record.id)

      # A claimant killed inside its publish transaction holds the row lock;
      # PostgreSQL rolls the transaction back when its connection is lost.
      locker =
        spawn(fn ->
          Repo.transaction(fn ->
            Repo.query!("SELECT 1 FROM search_documents WHERE id = $1 FOR UPDATE", [lost.id])
            send(parent, :locked)
            Process.sleep(:infinity)
          end)
        end)

      assert_receive :locked, 5_000
      ref = Process.monitor(locker)
      Process.exit(locker, :kill)
      assert_receive {:DOWN, ^ref, :process, ^locker, :killed}

      Process.sleep(2_100)
      assert eventually(fn -> Pipeline.drain([target]) == %{published: 1} end, 40)
      assert ids(a, "orphaned") == [to_string(record.id)]
      assert Pipeline.process(target, lost) == :superseded
      assert %{requested: 1, satisfied: 1, due: false} = doc("articles", record.id)
    end

    test "concurrent claimants take disjoint batches and concurrent writers coalesce", %{a: a} do
      records = for i <- 1..20, do: article(a, title: "Batch #{i}")
      key = Target.new!(Articles).key

      claims =
        1..4
        |> Task.async_stream(fn _ -> Store.claim([key], 5, 300) end, max_concurrency: 4)
        |> Enum.flat_map(fn {:ok, claims} -> claims end)

      assert length(claims) == 20
      assert claims |> Enum.map(& &1.source_id) |> Enum.uniq() |> length() == 20

      [first | _] = records

      1..10
      |> Task.async_stream(fn i -> change!(Repo.get!(Article, first.id), title: "Edit #{i}") end,
        max_concurrency: 10
      )
      |> Stream.run()

      assert %{requested: 11, rows: 1} = doc(key, first.id)
    end

    test "transient failures retry with bounded attempts and keep failure state", %{a: a} do
      record = article(a, title: "Fails")
      target = Target.new!(Articles)

      for _ <- 1..2 do
        [claim] = Store.claim([target.key], 10, 300)
        Store.fail(claim, "upstream timeout", 2)

        Repo.query!(
          "UPDATE search_documents SET due_at = now() WHERE resource = 'articles' AND status <> 'failed'"
        )
      end

      assert %{status: "failed", due: false} = doc("articles", record.id)
      assert Maintenance.status(Articles).failed == 1
      assert {:ok, %{failed: 1, requested: 0}} = Maintenance.reconcile(Articles)
      assert {:ok, %{requested: 1}} = Maintenance.retry(Articles)
      assert {:ok, %{requested: 0}} = Maintenance.retry(Articles)
      drain()
      assert ids(a, "fails") == [to_string(record.id)]
    end
  end

  describe "dependencies" do
    test "explicit indexing loads the full declared association path", %{a: a} do
      mentor = Repo.insert!(%Author{name: "Hopper"})
      author = Repo.insert!(%Author{name: "Ada", mentor_id: mentor.id})
      record = article(a, title: "Essay", author_id: author.id)
      Search.index!(Mentored, record, sync: true)
      assert ids(a, "hopper", resource: Mentored) == [to_string(record.id)]
    end

    test "a dependency commit immediately after preload cannot certify stale text", %{a: a} do
      author = Repo.insert!(%Author{name: "Oldname"})
      record = article(a, title: "Essay", author_id: author.id)
      handler = make_ref()

      :ok =
        :telemetry.attach(
          handler,
          [:goodbase, :repo, :query],
          &__MODULE__.rename_after_read/4,
          {self(), author}
        )

      try do
        assert {:error, :stale} = Search.index(Articles, record, sync: true)
      after
        :telemetry.detach(handler)
      end

      assert ids(a, "oldname") == []
      drain()
      assert ids(a, "newname") == [to_string(record.id)]
    end

    test "a change only read by retrieval_content invalidates the previous passage", %{a: a} do
      for sql <- Maintenance.tracking_sql(Passages).up, do: Repo.query!(sql)

      try do
        article = article(a, title: "Title", body: "Original")
        drain()
        assert {:ok, [_]} = Search.retrieve(a, "original", resource: Passages)
        change!(article, body: "Revised")
        assert {:ok, []} = Search.retrieve(a, "original", resource: Passages)
        drain()
        assert {:ok, [_]} = Search.retrieve(a, "revised", resource: Passages)
      after
        for sql <- Maintenance.tracking_sql(Passages).down, do: Repo.query!(sql)
      end
    end

    test "refresh revives automatic work after exhausting retries", %{a: a} do
      record = article(a, title: "Recovered")
      {_, claim} = claim(Articles)
      Store.fail(claim, "timeout", 1)
      assert Maintenance.status(Articles).failed == 1
      assert {:ok, _} = Search.refresh(Articles, [record.id])
      drain()
      assert ids(a, "recovered") == [to_string(record.id)]
    end

    test "a rename hides strict versions before, during and after enumeration", %{a: a} do
      TestEnv.put_env_on_exit(:goodbase_search, GoodBase.Search.Indexing, batch_size: 2)
      author = Repo.insert!(%Author{name: "Ada"})
      records = for i <- 1..3, do: article(a, title: "Essay #{i}", author_id: author.id)
      drain()
      assert length(ids(a, "ada")) == 3

      change!(author, name: "Grace")
      assert ids(a, "ada") == []
      assert length(ids(a, "ada", resource: EventualArticles)) == 3

      Pipeline.drain_once([Target.new!(Articles)])
      assert length(ids(a, "grace")) == 2
      assert ids(a, "ada") == []

      drain()
      assert length(ids(a, "grace")) == 3

      change!(hd(records), title: "Essay revised")
      {target, held} = claim(Articles)
      built = build(target, held)
      change!(Repo.get!(Author, author.id), name: "Hopper")
      assert Store.publish(held, built) == :stale
      assert %{due: true} = doc("articles", held.source_id)

      drain()
      assert length(ids(a, "hopper")) == 3
      assert ids(a, "revised") == [to_string(hd(records).id)]
    end

    test "has_many membership changes invalidate the parent, including new children", %{a: a} do
      record = article(a, title: "Thread")
      drain()
      assert ids(a, "thread", resource: Commented) == [to_string(record.id)]

      comment = Repo.insert!(%Comment{body: "first reply"})
      comment = change!(comment, article_id: record.id)
      assert ids(a, "thread", resource: Commented) == []
      drain()
      assert ids(a, "reply", resource: Commented) == [to_string(record.id)]

      detached = change!(comment, article_id: nil)
      Repo.delete!(detached)
      assert ids(a, "thread", resource: Commented) == []
      drain()
      assert ids(a, "reply", resource: Commented) == []
      assert ids(a, "thread", resource: Commented) == [to_string(record.id)]
    end
  end

  describe "has_one dependencies" do
    test "insert, reassignment and delete invalidate every affected parent", %{a: a} do
      one = article(a, title: "First host")
      two = article(a, title: "Second host")
      drain()
      host_ids = Enum.sort([to_string(one.id), to_string(two.id)])
      assert Enum.sort(ids(a, "host", resource: Summarized)) == host_ids

      summary = Repo.insert!(%Summary{article_id: one.id, text: "quarterly recap"})
      assert ids(a, "host", resource: Summarized) == [to_string(two.id)]
      drain()
      assert ids(a, "recap", resource: Summarized) == [to_string(one.id)]

      summary = change!(summary, article_id: two.id)
      assert ids(a, "host", resource: Summarized) == []
      drain()
      assert ids(a, "recap", resource: Summarized) == [to_string(two.id)]
      assert Enum.sort(ids(a, "host", resource: Summarized)) == host_ids

      Repo.delete!(summary)
      assert ids(a, "host", resource: Summarized) == [to_string(one.id)]
      drain()
      assert ids(a, "recap", resource: Summarized) == []
      assert Enum.sort(ids(a, "host", resource: Summarized)) == host_ids
    end
  end

  describe "indexed search" do
    test "forbidden matches never fill the page and revocation is immediate", %{a: a, b: b} do
      for i <- 1..25, do: article(b, title: "Acme #{i}")
      mine = for i <- 1..3, do: article(a, title: "Acme mine #{i}")
      drain()

      assert Enum.sort(ids(a, "acme", resource: Articles, limit: 5)) ==
               Enum.sort(Enum.map(mine, &to_string(&1.id)))

      Repo.update_all(from(r in Article, where: r.id == ^hd(mine).id), set: [status: "secret"])
      assert length(ids(a, "acme", resource: EventualArticles)) == 2
      assert length(ids(a, "acme")) == 2
    end

    test "flat pages are stable across resources and bound to the request", %{a: a} do
      for i <- 1..5, do: article(a, title: "Widget #{i}")
      {:ok, _} = Search.index(a, Docs, %{id: "widget", title: "Widget guide", content: "Widgets"})
      drain()

      opts = [mode: :indexed, resources: [Articles, Docs], limit: 4]
      first = Search.search!(a, "widget", opts)
      assert length(first.results) == 4
      assert first.has_more?
      second = Search.search!(a, "widget", [after: first.next_after] ++ opts)
      assert length(second.results) == 2
      refute second.has_more?

      all = first.results ++ second.results
      assert length(Enum.uniq_by(all, &{&1.resource, &1.id})) == 6
      assert Enum.any?(all, &(&1.resource == :search_it_docs))
      assert all == Enum.sort_by(all, &{-&1.score, Atom.to_string(&1.resource), &1.id})

      assert {:error, :invalid_cursor} =
               Search.search(a, "widgets", [after: first.next_after] ++ opts)
    end

    test "unsupported targets and filters are rejected before dispatch", %{a: a} do
      assert {:error, {:validation, %{resources: :invalid}}} =
               Search.search(a, "x", mode: :indexed, resources: [Articles, Plain])

      assert {:error, {:validation, %{filters: :invalid}}} =
               Search.search(a, "x",
                 mode: :indexed,
                 resources: [Articles, Docs],
                 filters: %{status: :draft}
               )

      assert {:error, {:validation, %{limit: :invalid}}} =
               Search.search(a, "x", mode: :indexed, resource: Articles, limit: 101)

      assert {:error, {:validation, %{options: :invalid}}} =
               Search.search(a, "x", mode: :indexed, resource: Articles, per_group: 2)
    end

    test "typed filters apply and INV-1042 matches as a keyword", %{a: a} do
      draft = article(a, title: "Invoice INV-1042", status: "draft")
      article(a, title: "Invoice INV-2000", status: "published")
      drain()

      assert ids(a, "INV-1042") == [to_string(draft.id)]

      assert ids(a, "invoice", resource: Articles, filters: %{"status" => "draft"}) == [
               to_string(draft.id)
             ]

      assert {:ok, %{results: []}} = Search.search(a, "  ", mode: :indexed, resource: Articles)
    end
  end

  describe "collections" do
    test "similarity excludes the seed before filling the 30 passage window", %{a: a} do
      content = Enum.map_join(1..31, "\n", fn _ -> "# Refunds\nRefunds refunds" end)
      Search.index!(a, Docs, %{id: "seed", content: content})
      Search.index!(a, Docs, %{id: "other", content: "Refunds"})
      drain()

      assert {:ok, %{data: [%{id: "other"}]}} =
               Search.similar(a, {:id, "seed"}, resource: Docs, strategy: :keyword)
    end

    test "writes need their own permission and stay in the writer's account", %{a: a, b: b} do
      reader = %{a | role: :reader}

      doc = %{
        id: "billing/refunds",
        title: "Refund policy",
        content: "Refunds take 30 days",
        metadata: %{url: "/help/refunds", secret: "x"}
      }

      assert {:error, :unauthorized} = Search.index(reader, Docs, doc)
      assert {:error, :unauthorized} = Search.delete(reader, Docs, "billing/refunds")
      assert {:ok, _} = Search.index(a, Docs, doc)
      assert {:ok, _} = Search.index(b, Docs, %{doc | content: "Account B refunds"})
      assert {:ok, _} = Search.index(a, Docs, %{doc | content: "Refunds take 14 days"})
      drain()

      assert [%{id: "billing/refunds", metadata: %{"url" => "/help/refunds"} = metadata}] =
               Search.search!(reader, "14", mode: :indexed, resource: Docs).results

      refute Map.has_key?(metadata, "secret")
      assert Search.search!(b, "14", mode: :indexed, resource: Docs).results == []

      assert {:error, :unavailable} =
               Search.search(%{a | role: :none}, "14", mode: :indexed, resource: Docs)

      assert {:ok, _} = Search.delete(a, Docs, "billing/refunds")
      drain()
      assert Search.search!(a, "refunds", mode: :indexed, resource: Docs).results == []
      assert [_] = Search.search!(b, "refunds", mode: :indexed, resource: Docs).results
    end

    test "rebuilding derived state reproduces source text and metadata", %{a: a} do
      for i <- 1..3 do
        Search.index!(a, Docs, %{
          id: "doc-#{i}",
          title: "Doc #{i}",
          content: "# Part\n\nBody #{i}",
          metadata: %{url: "/#{i}"}
        })
      end

      drain()

      snapshot = fn ->
        Repo.query!("""
        SELECT d.source_id, v.title, v.content, v.metadata, v.content_hash
        FROM search_documents d JOIN search_document_versions v ON v.id = d.active_version_id
        WHERE d.resource = 'search_it_docs' ORDER BY 1
        """).rows
      end

      before = snapshot.()

      originals =
        Repo.query!(
          "SELECT * FROM search_collection_originals WHERE collection = 'search_it_docs' ORDER BY external_id"
        ).rows

      assert {:ok, %{finished: true}} = Maintenance.rebuild(Docs)
      assert snapshot.() == []
      drain()
      assert snapshot.() == before

      assert Repo.query!(
               "SELECT * FROM search_collection_originals WHERE collection = 'search_it_docs' ORDER BY external_id"
             ).rows == originals
    end
  end

  describe "retrieval" do
    test "returns ordered, versioned passages with sections and offsets", %{a: a} do
      content =
        "Intro text.\n\n# Refunds\n\nWe refund within 30 days.\n\n# Shipping\n\nShipping takes 5 days."

      {:ok, _} =
        Search.index(a, Docs, %{
          id: "policy",
          title: "Policy",
          content: content,
          metadata: %{url: "/p"}
        })

      drain()

      assert {:ok, []} = Search.retrieve(a, "   ", resource: Docs)
      assert {:ok, [top | rest]} = Search.retrieve(a, "how many days for refunds", resource: Docs)
      assert %{resource: :search_it_docs, id: "policy", section: "Refunds", position: 1} = top
      assert binary_part(content, top.start, top.end - top.start) == top.text
      assert is_integer(top.version)
      assert Enum.map(rest, & &1.section) == ["Shipping"]

      assert {:error, {:validation, %{question: :invalid}}} =
               Search.retrieve(a, String.duplicate("a", 8001), resource: Docs)

      assert {:error, {:validation, %{limit: :invalid}}} =
               Search.retrieve(a, "x", resource: Docs, limit: 31)

      assert {:error, {:validation, %{resources: :invalid}}} =
               Search.retrieve(a, "x", resource: EventualArticles)
    end

    test "API and global search exposure never enable retrieval", %{a: a} do
      TestEnv.put_env_on_exit(:goodbase_search, :resources, [Articles])
      TestEnv.put_env_on_exit(:goodbase_search, :collections, [Docs])
      record = article(a, title: "Exposed", body: "# Setup\n\nExposed install guide.")
      {:ok, _} = Search.index(a, Docs, %{id: "guide", content: "Exposed install guide."})
      drain()

      assert [%{id: id}] =
               Search.search!(a, "exposed", mode: :indexed, consumer: :api, resource: Articles).results

      assert id == to_string(record.id)
      assert [_ | _] = Search.search!(a, "exposed", mode: :indexed).results

      for consumer <- [:api, :global_search, :command_palette, :mcp] do
        assert {:error, :unavailable} = Search.retrieve(a, "install", consumer: consumer)

        assert {:error, :unavailable} =
                 Search.retrieve(a, "install", resource: Articles, consumer: consumer)

        assert {:error, :unavailable} =
                 Search.retrieve(a, "install", resource: Docs, consumer: consumer)
      end

      assert {:ok, [_, _]} = Search.retrieve(a, "install")
    end

    test "resource passages respect live visibility", %{a: a, b: b} do
      record = article(a, title: "Guide", body: "# Setup\n\nInstall the agent.")
      article(b, title: "Guide", body: "# Setup\n\nInstall the agent elsewhere.")
      drain()

      assert {:ok, [%{id: id, section: "Setup", metadata: %{"status" => "published"}}]} =
               Search.retrieve(a, "install agent", resource: Articles)

      assert id == to_string(record.id)
    end
  end

  describe "maintenance" do
    test "backfill holds collection originals until its requests commit", %{a: a} do
      Search.index!(a, Docs, %{id: "lock", content: "Backfill"})

      Repo.transaction(fn ->
        assert {:ok, %{finished: true}} = Maintenance.reindex(Docs)

        concurrent =
          Task.async(fn ->
            Repo.query(
              "SELECT 1 FROM search_collection_originals WHERE collection = 'search_it_docs' AND external_id = 'lock' FOR UPDATE NOWAIT"
            )
          end)

        assert {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} =
                 Task.await(concurrent)
      end)

      Search.delete!(a, Docs, "lock")
      assert doc("search_it_docs", "lock").deleted
    end

    test "synchronous maintenance publishes without a background worker", %{a: a} do
      first = article(a, title: "Maintenance one")
      assert {:ok, %{finished: true}} = Maintenance.reindex(SyncArticles, batch_size: 1)
      assert ids(a, "maintenance", resource: SyncArticles) == [to_string(first.id)]
      article(a, title: "Maintenance two")
      assert {:ok, %{missing: 1}} = Maintenance.reconcile(SyncArticles)
      assert length(ids(a, "maintenance", resource: SyncArticles)) == 2
      assert {:ok, %{finished: true}} = Maintenance.rebuild(SyncArticles)
      assert length(ids(a, "maintenance", resource: SyncArticles)) == 2
    end

    test "reusing a deleted collection ID never serves the former version", %{a: a} do
      Search.index!(a, EventualDocs, %{id: "same", content: "Former"})
      drain()
      assert ids(a, "former", resource: EventualDocs) == ["same"]
      Search.delete!(a, EventualDocs, "same")
      Search.index!(a, EventualDocs, %{id: "same", content: "Replacement"})
      assert ids(a, "former", resource: EventualDocs) == []
      drain()
      assert ids(a, "replacement", resource: EventualDocs) == ["same"]
    end

    test "an interrupted backfill resumes without duplicates or lost writes", %{a: a} do
      Repo.query!("ALTER SEQUENCE search_it_articles_id_seq RESTART WITH 9")
      records = for i <- 1..7, do: article(a, title: "Backfill #{i}")

      assert {:ok, %{finished: false, status: %{backfill: %{cursor: "11"}}}} =
               Maintenance.reindex(ExplicitArticles, batch_size: 3, max_batches: 1)

      assert Maintenance.status(ExplicitArticles).pending == 3
      first_batch = Enum.take(records, 3)
      generations = fn -> Enum.map(first_batch, &doc("explicit_articles", &1.id).requested) end
      before_resume = generations.()

      assert {:ok, %{finished: false, status: %{backfill: %{requested: 6}}}} =
               Maintenance.reindex(ExplicitArticles, batch_size: 3, max_batches: 1)

      assert generations.() == before_resume

      late = article(a, title: "Backfill late")
      {:ok, _} = Search.index(ExplicitArticles, late)
      assert {:ok, %{finished: true}} = Maintenance.reindex(ExplicitArticles, batch_size: 3)
      drain()

      expected = Enum.map(records ++ [late], &to_string(&1.id)) |> Enum.sort()
      assert Enum.sort(ids(a, "backfill", resource: ExplicitArticles, limit: 100)) == expected
      assert Maintenance.status(ExplicitArticles).ready == 8
    end

    test "the authorized plan and telemetry exclude questions and document bodies", %{a: a} do
      Search.index!(a, Docs, %{id: "private", content: "sensitive body"})
      drain()
      handler = make_ref()

      :ok =
        :telemetry.attach(
          handler,
          [:goodbase, :search, :query, :stop],
          &__MODULE__.capture/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      assert {:ok, _} = Search.search(a, "sensitive", resource: Docs, mode: :indexed)
      assert_receive {:measurement, %{duration: duration} = measurements, metadata}
      assert duration >= 0

      assert {:ok, %{ranking: :ts_rank, indexes: indexes} = plan} =
               Search.Indexed.explain(a, Docs, "sensitive")

      assert is_list(indexes)
      refute inspect({measurements, metadata, plan}) =~ "sensitive"

      assert {:error, :unavailable} =
               Search.Indexed.explain(%{a | role: :denied}, Docs, "sensitive")
    end

    test "pruning requires policy and preserves protected retired versions and their chunks", %{
      a: a,
      b: b
    } do
      Search.index!(a, Docs, %{id: "same", content: "former"})
      Search.index!(b, Docs, %{id: "same", content: "another"})
      drain()
      Search.index!(a, Docs, %{id: "same", content: "current"})
      Search.index!(b, Docs, %{id: "same", content: "latest"})
      drain()

      assert %{documents: 1, ready: 1, chunks: 1, coverage: 1.0, active_generation: 2} =
               Maintenance.status(Docs, account_id: a.account.id)

      assert ids(a, "former", resource: Docs) == []
      assert ids(b, "another", resource: Docs) == []
      assert {:error, :invalid_retention_or_batch} = Search.Operations.prune(Docs, delete: true)

      policy = [seconds: 3600, protected_versions: []]
      TestEnv.put_env_on_exit(:goodbase_search, :retention, policy)
      assert {:ok, %{versions: []}} = Search.Operations.prune(Docs)

      Repo.query!("""
      UPDATE search_document_versions v SET inserted_at = now() - interval '1 day'
      FROM search_documents d WHERE d.id = v.document_id AND d.resource = 'search_it_docs'
      """)

      Repo.query!("""
      UPDATE search_documents SET published_at = now() - interval '1 day'
      WHERE resource = 'search_it_docs'
      """)

      assert {:ok, %{preview: true, versions: [keep, remove], chunks: 2, deleted: 0}} =
               Search.Operations.prune(Docs)

      Application.put_env(
        :goodbase_search,
        :retention,
        Keyword.put(policy, :protected_versions, [keep])
      )

      assert {:ok, %{versions: [^remove], chunks: 1, deleted: 0}} = Search.Operations.prune(Docs)

      assert {:ok, %{preview: false, versions: [^remove], chunks: 1, deleted: 1}} =
               Search.Operations.prune(Docs, delete: true)

      Application.put_env(:goodbase_search, :retention, policy)
      assert {:ok, %{versions: [^keep], chunks: 1}} = Search.Operations.prune(Docs)
      assert ids(a, "current", resource: Docs) == ["same"]
      assert ids(b, "latest", resource: Docs) == ["same"]
    end

    test "reconciliation finds missing, orphaned, failed and definition-stale documents", %{a: a} do
      kept = article(a, title: "Reconcile kept")
      orphan = article(a, title: "Reconcile orphan")
      stale = article(a, title: "Reconcile stale")
      Search.index_many(ExplicitArticles, [kept, orphan, stale])
      drain()

      missing = article(a, title: "Reconcile missing")
      Repo.delete!(orphan)

      Repo.query!(
        """
        UPDATE search_document_versions v SET definition_version = 'old'
        FROM search_documents d WHERE d.id = v.document_id AND d.resource = 'explicit_articles'
          AND d.source_id = $1
        """,
        [to_string(stale.id)]
      )

      assert {:ok, %{missing: 1, orphaned: 1, failed: 0, definition_stale: 1}} =
               Maintenance.reconcile(ExplicitArticles)

      drain()

      assert Enum.sort(ids(a, "reconcile", resource: ExplicitArticles)) ==
               Enum.sort(Enum.map([kept, stale, missing], &to_string(&1.id)))
    end
  end

  describe "PgFlow" do
    setup %{selector: selector} do
      :ok = Application.stop(:goodbase_search)
      on_exit(fn -> :ok = Application.start(:goodbase_search) end)
      TestEnv.put_env_on_exit(:pgflow, :repo, Repo)
      TestEnv.put_env_on_exit(:goodbase, :workload_selector, selector)
      TestEnv.put_env_on_exit(:goodbase, :selected_workloads, MapSet.new())
      GoodBase.Workloads.configure!()
      TestEnv.put_env_on_exit(:goodbase_search, :resources, [ExplicitArticles, SyncArticles])
      TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, %{"test" => []})
      TestEnv.put_env_on_exit(:goodbase_search, Search.Indexing, drain_interval: 120_000)

      TestEnv.put_env_on_exit(:goodbase, PgFlow,
        repo: Repo,
        jobs: [],
        flows: [],
        signal_strategy: :polling
      )

      for child <- GoodBase.PgFlow.children(), do: start_supervised!(child)
      :ok = Application.start(:goodbase_search)
      on_exit(fn -> Application.stop(:goodbase_search) end)
    end

    @tag selector: "none"
    test "a producer queries and enqueues committed requests without draining", %{a: a} do
      refute Drainer.running?()
      refute Process.whereis(PgFlow.Supervisor)
      on_exit(fn -> drop_pgflow_job(Search.Indexing.Job) end)
      definition = Search.Indexing.Job.__pgflow_definition__()
      assert {:ok, _} = Bootstrap.prepare(Repo, definition)

      record = article(a, title: "Queued")
      Search.index!(SyncArticles, record)
      assert ids(a, "queued", resource: SyncArticles) == [to_string(record.id)]
      {:ok, _} = Repo.transact(fn -> Search.index(ExplicitArticles, record) end)
      assert ids(a, "queued", resource: ExplicitArticles) == []

      assert [[%{}]] =
               Repo.query!(
                 "SELECT input FROM pgflow.runs WHERE flow_slug = 'goodbase_search_drain'"
               ).rows
    end

    @tag selector: "goodbase_search:vectors"
    test "vectors run at the Search concurrency limit without draining" do
      on_exit(fn -> drop_pgflow_job(Search.Vectors.Job) end)
      refute Drainer.running?()
      refute PgFlow.check_worker(Search.Indexing.Job)
      assert %{max_concurrency: 2} = PgFlow.check_worker(Search.Vectors.Job)
    end

    @tag selector: "goodbase_search:drain", timeout: 60_000
    test "a committed async request is processed by a real PgFlow run", %{a: a} do
      on_exit(fn -> drop_pgflow_job(Search.Indexing.Job) end)
      assert Drainer.running?()
      refute PgFlow.check_worker(Search.Vectors.Job)
      Drainer.drain_now()

      record = article(a, title: "Flowing")
      {:ok, _} = Repo.transact(fn -> Search.index(ExplicitArticles, record) end)

      assert eventually(fn -> ids(a, "flowing", resource: ExplicitArticles) != [] end)

      assert eventually(fn ->
               Repo.query!(
                 "SELECT 1 FROM pgflow.runs WHERE flow_slug = 'goodbase_search_drain' AND status = 'completed' LIMIT 1"
               ).rows == [[1]]
             end)
    end
  end

  def rename_after_read(_, _, %{source: "search_it_authors"}, {pid, author}) when pid == self() do
    Task.async(fn -> change!(author, name: "Newname") end) |> Task.await()
  end

  def rename_after_read(_, _, _, _), do: :ok

  test "scheduled pages resume after drainer restart and converge across moves and deletes", %{
    a: a,
    b: b
  } do
    TestEnv.put_env_on_exit(:goodbase_search, Search.Indexing, batch_size: 1)
    target = Target.new!(ScheduledArticles)
    opts = [targets: [target], name: :scheduled_test, interval: 60_000, pgflow: false]
    first = article(a, title: "Orchard")
    second = article(a, title: "Garden")
    pid = start_supervised!({Drainer, opts})
    :sys.get_state(pid)
    assert Maintenance.status(ScheduledArticles).scheduled.cursor == to_string(first.id)
    assert ids(a, "orchard", resource: ScheduledArticles) == [to_string(first.id)]
    assert ids(a, "garden", resource: ScheduledArticles) == []
    stop_supervised!(Drainer)
    later = article(a, title: "Cherry")
    pid = start_supervised!({Drainer, opts})
    :sys.get_state(pid)

    assert %{scheduled: %{phase: "identities", requested: 2}} =
             Maintenance.status(ScheduledArticles)

    assert ids(a, "garden", resource: ScheduledArticles) == [to_string(second.id)]
    assert ids(a, "cherry", resource: ScheduledArticles) == []
    change!(first, status: "secret")
    assert ids(a, "orchard", resource: ScheduledArticles) == []
    assert {:ok, []} = Search.retrieve(a, "orchard", resource: ScheduledArticles)
    change!(Repo.reload!(first), account_id: b.account.id, title: "Harvest", status: "published")
    Repo.delete!(second)

    for scope <- [a, b] do
      assert ids(scope, "orchard", resource: ScheduledArticles) == []
      assert ids(scope, "garden", resource: ScheduledArticles) == []
      assert {:ok, []} = Search.retrieve(scope, "orchard", resource: ScheduledArticles)
    end

    for _ <- 1..2, do: assert(%{published: 1} = Drainer.drain_now(pid))

    assert %{scheduled: %{phase: "finished", requested: 4}, deleted: 2} =
             Maintenance.status(ScheduledArticles)

    assert %{} == Drainer.drain_now(pid)
    assert {:ok, %{requested: 2, scanned: 2}} = Maintenance.scheduled(ScheduledArticles)
    assert %{published: 2} = Pipeline.drain([target])
    assert ids(b, "harvest", resource: ScheduledArticles) == [to_string(first.id)]
    assert ids(a, "cherry", resource: ScheduledArticles) == [to_string(later.id)]
    change!(later, title: "Apple")
    assert {:ok, %{finished: true}} = Maintenance.scheduled(ScheduledArticles)
    assert {:ok, _} = Maintenance.scheduled(ScheduledArticles)
    Pipeline.drain([target])
    assert ids(a, "apple", resource: ScheduledArticles) == [to_string(later.id)]

    assert [[1]] =
             Repo.query!(
               """
               SELECT count(*) FROM search_document_versions v JOIN search_documents d ON d.id=v.document_id
               WHERE d.resource=$1 AND d.account_id=$2::text::uuid
               """,
               [target.key, b.account.id]
             ).rows
  end

  test "synchronous publication retires the old lease without letting it clear the next one", %{
    a: a
  } do
    record = article(a, title: "Orchard")
    assert {:ok, %{requested: 1}} = Maintenance.scheduled(ScheduledArticles)
    {target, old} = claim(ScheduledArticles)
    assert {:ok, _} = Search.index(ScheduledArticles, record, sync: true)

    assert [[nil, nil, nil]] =
             Repo.query!(
               "SELECT lease_token, lease_generation, lease_expires_at FROM search_documents WHERE id=$1",
               [old.id]
             ).rows

    change!(record, title: "Harvest")
    assert {:ok, %{finished: true}} = Maintenance.scheduled(ScheduledArticles)
    assert {:ok, %{requested: 1}} = Maintenance.scheduled(ScheduledArticles)
    {_, current} = claim(ScheduledArticles)
    assert :superseded = Store.publish(old, :deleted)
    assert :published = Pipeline.process(target, current)
    assert %{satisfied: 3, title: "Harvest"} = doc(target.key, record.id)
  end

  test "the drainer renews a finished sweep and recovers an expired settled lease", %{a: a} do
    TestEnv.put_env_on_exit(:goodbase_search, Search.Indexing, scheduled_interval: 60_000)
    target = Target.new!(ScheduledArticles)
    record = article(a, title: "Orchard")
    opts = [targets: [target], name: :scheduled_test, interval: 60_000, pgflow: false]
    pid = start_supervised!({Drainer, opts})
    :sys.get_state(pid)
    assert Drainer.drain_now(pid) == %{}
    assert %{scheduled: %{phase: "finished"}, ready: 1} = Maintenance.status(ScheduledArticles)

    Repo.query!("""
    UPDATE search_documents SET lease_token = gen_random_uuid(), lease_generation = 1,
      lease_expires_at = now() - interval '1 minute' WHERE resource = 'scheduled_articles'
    """)

    change!(record, title: "Harvest")
    assert Drainer.drain_now(pid) == %{}
    assert %{title: "Orchard"} = doc(target.key, record.id)

    Repo.query!("""
    UPDATE search_sweeps SET finished_at = now() - interval '2 minutes'
    WHERE resource = 'scheduled_articles'
    """)

    send(pid, :tick)
    :sys.get_state(pid)
    assert %{satisfied: 2, title: "Harvest"} = doc(target.key, record.id)
    assert %{leased: 0, ready: 1} = Maintenance.status(ScheduledArticles)
  end

  test "unchanged sweeps settle generations without restarting retired version retention", %{a: a} do
    TestEnv.put_env_on_exit(:goodbase_search, :retention, seconds: 3600, protected_versions: [])
    target = Target.new!(ScheduledArticles)
    record = article(a, title: "Orchard")
    Search.index!(ScheduledArticles, record, sync: true)

    [[retired]] =
      Repo.query!("""
      UPDATE search_document_versions v SET inserted_at = now() - interval '1 day'
      FROM search_documents d WHERE d.id = v.document_id AND d.resource = 'scheduled_articles'
      RETURNING v.id
      """).rows

    backdate = """
    UPDATE search_documents SET published_at = now() - interval '1 day'
    WHERE resource = 'scheduled_articles'
    """

    Repo.query!(backdate)
    change!(record, title: "Harvest")
    assert {:ok, %{requested: 1}} = Maintenance.scheduled(ScheduledArticles)
    assert %{published: 1} = Pipeline.drain([target])
    assert {:ok, %{versions: []}} = Search.Operations.prune(ScheduledArticles)

    Repo.query!(backdate)
    assert {:ok, %{finished: true}} = Maintenance.scheduled(ScheduledArticles)
    assert {:ok, %{requested: 1}} = Maintenance.scheduled(ScheduledArticles)
    assert %{published: 1} = Pipeline.drain([target])
    assert %{status: "ready", satisfied: 3, version: 3, due: false} = doc(target.key, record.id)

    assert {:ok, %{versions: [^retired], deleted: 1}} =
             Search.Operations.prune(ScheduledArticles, delete: true)

    assert ids(a, "harvest", resource: ScheduledArticles) == [to_string(record.id)]
  end

  test "scheduled cursors retain numeric order across digit boundaries", %{a: a} do
    for id <- [9, 10, 11], do: article(a, id: id, title: "Article #{id}")

    assert {:ok, %{cursor: "10", scanned: 2}} =
             Maintenance.scheduled(ScheduledArticles, batch_size: 2)

    assert {:ok, %{phase: "identities", scanned: 1}} =
             Maintenance.scheduled(ScheduledArticles, batch_size: 2)
  end

  test "competing sweeps cannot advance an uncommitted cursor or steal a lease", %{a: a} do
    article(a, title: "Pear")

    assert {:error, :stop} =
             Repo.transaction(fn ->
               assert {:ok, %{requested: 1}} = Maintenance.scheduled(ScheduledArticles)

               assert {:ok, :busy} =
                        Task.async(fn -> Maintenance.scheduled(ScheduledArticles) end)
                        |> Task.await()

               Repo.rollback(:stop)
             end)

    assert Maintenance.status(ScheduledArticles).scheduled == nil
    assert {:ok, %{requested: 1}} = Maintenance.scheduled(ScheduledArticles)
    {target, leased} = claim(ScheduledArticles)
    assert {:ok, %{finished: true}} = Maintenance.scheduled(ScheduledArticles)
    assert {:ok, %{requested: 0}} = Maintenance.scheduled(ScheduledArticles)
    assert :published = Pipeline.process(target, leased)
    assert {:error, :not_scheduled} = Maintenance.scheduled(Articles)
  end

  defp restart_search do
    :ok = Application.stop(:goodbase_search)

    on_exit(fn ->
      Application.stop(:goodbase_search)
      Application.put_env(:goodbase_search, :resources, [])
      :ok = Application.start(:goodbase_search)
    end)

    :ok = Application.start(:goodbase_search)
  end

  defp drop_pgflow_job(job) do
    Sandbox.mode(Repo, :auto)
    slug = to_string(job.__pgflow_slug__())

    for table <- ~w(step_tasks step_states runs deps steps flows),
        do: Repo.query!("DELETE FROM pgflow.#{table} WHERE flow_slug = $1", [slug])

    Repo.query!("DELETE FROM pgflow.workers WHERE queue_name = $1", [slug])

    Repo.query!("DELETE FROM pgflow.worker_functions WHERE function_name = $1", [
      "elixir:#{inspect(job)}"
    ])

    Repo.query!("SELECT pgmq.drop_queue($1) FROM pgmq.meta WHERE queue_name = $1", [slug])
  end

  defp eventually(fun, attempts \\ 300) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(50) && eventually(fun, attempts - 1)
    end
  end
end
