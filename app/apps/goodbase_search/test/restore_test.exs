defmodule GoodBase.Search.RestoreTest do
  # Real commits and a dynamic repo require a disposable database.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Repo, Search}
  alias GoodBase.Search.Indexing.{Pipeline, Target}
  alias GoodBase.Search.Maintenance

  defmodule RestoreDocs do
    use GoodBase.Search.Collection, name: :search_restore_docs

    retrieval do
      chunk_by(:markdown)
      strategy(:keyword)
    end

    metadata([:url])

    def authorized?(scope), do: scope.role in [:reader, :writer]
    def can_write?(scope, _action), do: scope.role == :writer
  end

  @key "search_restore_docs"
  @columns "account_id::text, external_id, title, content, format, metadata"

  setup do
    Sandbox.mode(Repo, :auto)
    cleanup()

    on_exit(fn ->
      Sandbox.mode(Repo, :auto)
      cleanup()
      Sandbox.mode(Repo, :manual)
    end)

    :ok
  end

  defp cleanup do
    Repo.query!("DELETE FROM search_documents WHERE resource = $1", [@key])
    Repo.query!("DELETE FROM search_collection_originals WHERE collection = $1", [@key])
  end

  defp drain, do: Pipeline.drain([Target.new!(RestoreDocs)])

  defp originals do
    Repo.query!(
      "SELECT #{@columns} FROM search_collection_originals WHERE collection = $1 ORDER BY 1, 2",
      [@key]
    ).rows
  end

  defp derived do
    Repo.query!(
      """
      SELECT d.account_id::text, d.source_id, v.title, v.content, v.metadata, v.content_hash,
        v.definition_version, (SELECT array_agg(c.text ORDER BY c.position) FROM search_chunks c
          WHERE c.version_id = v.id)
      FROM search_documents d JOIN search_document_versions v ON v.id = d.active_version_id
      WHERE d.resource = $1 AND NOT d.deleted ORDER BY 1, 2
      """,
      [@key]
    ).rows
  end

  defp hits(scope, term) do
    scope
    |> Search.search!(term, mode: :indexed, resource: RestoreDocs)
    |> Map.fetch!(:results)
    |> Enum.map(& &1.id)
    |> Enum.sort()
  end

  @tag timeout: 120_000
  test "restores originals, replays later deletions and rebuilds identical index data" do
    a = %{account: %{id: Ecto.UUID.generate()}, role: :writer}
    b = %{account: %{id: Ecto.UUID.generate()}, role: :writer}

    for i <- 1..4 do
      Search.index!(a, RestoreDocs, %{
        id: "doc-#{i}",
        title: "Policy #{i}",
        content: "# Refunds\n\nPolicy #{i} refund terms.\n\n# Shipping\n\nShips in #{i} days.",
        metadata: %{url: "/policy/#{i}", language: "en"}
      })
    end

    Search.index!(b, RestoreDocs, %{id: "doc-1", title: "Other tenant", content: "Policy terms"})
    drain()

    backup = originals()
    backed_up_at = DateTime.utc_now()
    Process.sleep(10)

    {:ok, _} = Search.delete(a, RestoreDocs, "doc-2")
    drain()
    live_originals = originals()
    live_derived = derived()
    assert length(live_originals) == 4

    deletions = Maintenance.deleted_since(RestoreDocs, backed_up_at)
    assert deletions == [{a.account.id, "doc-2"}]

    database = "goodbase_search_restore_#{System.unique_integer([:positive])}"
    Repo.query!("CREATE DATABASE #{database}")

    {:ok, restored} =
      Repo.start_link(
        name: nil,
        database: database,
        pool: DBConnection.ConnectionPool,
        pool_size: 2
      )

    Process.unlink(restored)

    try do
      # Only the apps search needs. A product's migrations may grant permissions of
      # plugins this suite sets aside.
      paths =
        for app <- [:goodbase, :goodbase_search],
            do: Application.app_dir(app, "priv/repo/migrations")

      Ecto.Migrator.run(Repo, paths, :up,
        all: true,
        log: false,
        log_migrations_sql: false,
        dynamic_repo: restored
      )

      Repo.put_dynamic_repo(restored)

      assert Repo.query!("SELECT count(*) FROM search_documents").rows == [[0]]

      for [account, id, title, content, format, metadata] <- backup do
        Repo.query!(
          """
          INSERT INTO search_collection_originals
            (account_id, collection, external_id, title, content, format, metadata,
             inserted_at, updated_at)
          VALUES ($1::text::uuid, $2, $3, $4, $5, $6, $7, now(), now())
          """,
          [account, @key, id, title, content, format, metadata]
        )
      end

      assert length(originals()) == 5

      # Replay deletions before serving restored data.
      assert {:ok, 1} = Maintenance.replay_deletions(RestoreDocs, deletions)
      assert originals() == live_originals

      assert {:ok, %{finished: true}} = Maintenance.reindex(RestoreDocs)
      drain()
      assert derived() == live_derived

      assert hits(a, "refund") == ["doc-1", "doc-3", "doc-4"]
      assert hits(b, "policy") == ["doc-1"]
    after
      Repo.put_dynamic_repo(Repo)
      GenServer.stop(restored)
      # DROP DATABASE can wait for an in-progress checkpoint on the private cluster.
      Repo.query!("DROP DATABASE IF EXISTS #{database} WITH (FORCE)", [], timeout: 90_000)
    end
  end
end
