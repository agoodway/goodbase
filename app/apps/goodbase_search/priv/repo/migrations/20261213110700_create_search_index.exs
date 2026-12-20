defmodule GoodBase.Search.Repo.Migrations.CreateSearchIndex do
  use Ecto.Migration

  def up do
    create table(:search_documents) do
      add :account_id, :uuid
      add :resource, :text, null: false
      add :source_id, :text, null: false
      # Monotonic per identity, including across deletion and reuse.
      add :requested_generation, :bigint, null: false, default: 0
      add :satisfied_generation, :bigint, null: false, default: 0
      add :active_version_id, :bigint
      add :status, :text, null: false, default: "pending"
      add :deleted, :boolean, null: false, default: false
      add :held, :boolean, null: false, default: false
      add :due_at, :utc_datetime_usec
      add :lease_token, :uuid
      add :lease_generation, :bigint
      add :lease_expires_at, :utc_datetime_usec
      add :attempts, :integer, null: false, default: 0
      add :last_error, :text
      add :published_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    execute """
    CREATE UNIQUE INDEX search_documents_identity
    ON search_documents (account_id, resource, source_id) NULLS NOT DISTINCT
    """

    execute """
    CREATE INDEX search_documents_due ON search_documents (due_at)
    WHERE due_at IS NOT NULL AND NOT held
    """

    create index(:search_documents, [:resource, :source_id])

    create table(:search_document_versions) do
      add :document_id, references(:search_documents, on_delete: :delete_all), null: false
      add :generation, :bigint, null: false
      add :title, :text
      add :content, :text, null: false, default: ""
      add :metadata, :map, null: false, default: %{}
      add :language, :text
      add :content_hash, :binary, null: false
      add :definition_version, :text, null: false
      add :dependencies, :map, null: false, default: %{}
      add :retrievable, :boolean, null: false, default: false
      add :search_vector, :tsvector, null: false
      add :inserted_at, :utc_datetime_usec, null: false, default: fragment("clock_timestamp()")
    end

    create index(:search_document_versions, [:document_id])

    execute "CREATE INDEX search_document_versions_vector ON search_document_versions USING gin (search_vector)"

    execute """
    ALTER TABLE search_documents ADD CONSTRAINT search_documents_active_version_fkey
    FOREIGN KEY (active_version_id) REFERENCES search_document_versions (id)
    ON DELETE SET NULL DEFERRABLE INITIALLY DEFERRED
    """

    create table(:search_chunks) do
      add :version_id, references(:search_document_versions, on_delete: :delete_all), null: false

      add :position, :integer, null: false
      add :section, :text
      add :text, :text, null: false
      add :start_offset, :integer
      add :end_offset, :integer
      add :token_count, :integer, null: false
      add :content_hash, :binary, null: false
      add :search_vector, :tsvector, null: false
    end

    create unique_index(:search_chunks, [:version_id, :position])
    execute "CREATE INDEX search_chunks_vector ON search_chunks USING gin (search_vector)"

    # Bumped in the source transaction when a shared dependency changes, so a
    # rename affecting many documents hides stale strict versions immediately.
    create table(:search_dependency_epochs, primary_key: false) do
      add :key, :text, primary_key: true
      add :epoch, :bigint, null: false, default: 0
    end

    create table(:search_dependency_fanouts) do
      add :resource, :text, null: false
      add :dependency, :text, null: false
      add :parent_id, :text, null: false
      add :epoch, :bigint, null: false
      add :cursor, :text
      add :due_at, :utc_datetime_usec, null: false
      add :lease_token, :uuid
      add :lease_expires_at, :utc_datetime_usec
    end

    create unique_index(:search_dependency_fanouts, [:resource, :dependency, :parent_id])

    # Originals are product data, not a rebuildable index.
    create table(:search_collection_originals) do
      add :account_id, :uuid, null: false
      add :collection, :text, null: false
      add :external_id, :text, null: false
      add :title, :text
      add :content, :text, null: false
      add :format, :text, null: false
      add :metadata, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:search_collection_originals, [:account_id, :collection, :external_id],
             name: :search_collection_originals_identity
           )

    create table(:search_tracking, primary_key: false) do
      add :resource, :text, primary_key: true
      add :signature, :text, null: false
      add :installed_at, :utc_datetime_usec, null: false, default: fragment("clock_timestamp()")
    end

    create table(:search_backfills, primary_key: false) do
      add :resource, :text, primary_key: true
      add :cursor, :text
      add :requested, :bigint, null: false, default: 0
      add :started_at, :utc_datetime_usec, null: false
      add :finished_at, :utc_datetime_usec
    end

    execute """
    CREATE FUNCTION goodbase_search_request(
      p_resource text, p_account uuid, p_source text, p_deleted boolean, p_held boolean
    ) RETURNS bigint LANGUAGE sql AS $$
      INSERT INTO search_documents AS d
        (account_id, resource, source_id, requested_generation, deleted, held, status,
         due_at, inserted_at, updated_at)
      VALUES (p_account, p_resource, p_source, 1, p_deleted, p_held,
              CASE WHEN p_held THEN 'held' ELSE 'pending' END,
              clock_timestamp(), clock_timestamp(), clock_timestamp())
      ON CONFLICT (account_id, resource, source_id) DO UPDATE SET
        requested_generation = d.requested_generation + 1,
        deleted = EXCLUDED.deleted,
        held = EXCLUDED.held,
        status = EXCLUDED.status,
        due_at = clock_timestamp(),
        attempts = 0,
        last_error = NULL,
        updated_at = clock_timestamp()
      RETURNING requested_generation
    $$
    """

    execute """
    CREATE FUNCTION goodbase_search_invalidate(p_resource text, p_dependency text, p_parent text)
    RETURNS void LANGUAGE sql AS $$
      INSERT INTO search_dependency_epochs AS e (key, epoch)
      VALUES (p_resource || ':' || p_dependency || ':' || p_parent, 1)
      ON CONFLICT (key) DO UPDATE SET epoch = e.epoch + 1;

      INSERT INTO search_dependency_fanouts AS f (resource, dependency, parent_id, epoch, cursor, due_at)
      SELECT p_resource, p_dependency, p_parent, epoch, NULL, clock_timestamp()
      FROM search_dependency_epochs WHERE key = p_resource || ':' || p_dependency || ':' || p_parent
      ON CONFLICT (resource, dependency, parent_id) DO UPDATE SET
        epoch = EXCLUDED.epoch, cursor = NULL, due_at = clock_timestamp();
    $$
    """
  end

  def down do
    execute "DROP FUNCTION goodbase_search_invalidate(text, text, text)"
    execute "DROP FUNCTION goodbase_search_request(text, uuid, text, boolean, boolean)"
    execute "ALTER TABLE search_documents DROP CONSTRAINT search_documents_active_version_fkey"
    drop table(:search_backfills)
    drop table(:search_tracking)
    drop table(:search_collection_originals)
    drop table(:search_dependency_fanouts)
    drop table(:search_dependency_epochs)
    drop table(:search_chunks)
    drop table(:search_document_versions)
    drop table(:search_documents)
  end
end
