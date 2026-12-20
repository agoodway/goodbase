defmodule GoodBase.Repo.Migrations.InstallSearchVectors do
  use Ecto.Migration

  def up do
    execute "CREATE EXTENSION IF NOT EXISTS vector"

    execute """
    CREATE TABLE search_embedding_models (
      id text PRIMARY KEY,
      provider text NOT NULL, model text NOT NULL,
      dimensions integer NOT NULL CHECK (dimensions BETWEEN 1 AND 16000),
      distance text NOT NULL CHECK (distance IN ('cosine_distance','l2_distance')),
      external boolean NOT NULL,
      state text NOT NULL DEFAULT 'staged' CHECK (state IN ('active','staged','recovering','retired')),
      checkpoint bigint, previous_id text, protected_until timestamptz,
      recovery bigint NOT NULL DEFAULT 0,
      UNIQUE (id, dimensions)
    )
    """

    execute "CREATE UNIQUE INDEX search_embedding_active ON search_embedding_models(state) WHERE state='active'"

    execute """
    CREATE TABLE search_embeddings (
      model_id text NOT NULL,
      chunk_id bigint NOT NULL REFERENCES search_chunks ON DELETE CASCADE,
      embedding vector NOT NULL,
      dimensions integer GENERATED ALWAYS AS (vector_dims(embedding)) STORED,
      FOREIGN KEY (model_id,dimensions) REFERENCES search_embedding_models(id,dimensions),
      PRIMARY KEY (model_id,chunk_id)
    )
    """

    execute "CREATE INDEX search_embeddings_chunk ON search_embeddings(chunk_id)"

    execute """
    CREATE TABLE search_embedding_changes (
      id bigserial PRIMARY KEY, resource text NOT NULL,
      document_id bigint, account_id uuid, generation bigint,
      old_version bigint, new_version bigint, deleted boolean
    )
    """

    execute "CREATE INDEX search_embedding_latest ON search_embedding_changes(resource, id DESC)"

    execute """
    CREATE FUNCTION search_embedding_change(target text, doc search_documents DEFAULT NULL,
      previous bigint DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM pg_advisory_xact_lock_shared(50705002, hashtext(target));
      INSERT INTO search_embedding_changes(resource,document_id,account_id,generation,old_version,new_version,deleted)
      VALUES (target, doc.id, doc.account_id, doc.requested_generation, previous, doc.active_version_id, doc.deleted);
    END $$
    """

    execute """
    CREATE FUNCTION search_embedding_epoch() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF OLD.key IS NOT NULL AND OLD.key IS DISTINCT FROM NEW.key THEN
        PERFORM search_embedding_change(split_part(OLD.key, ':', 1));
      END IF;
      IF NEW.key IS NOT NULL THEN
        PERFORM search_embedding_change(split_part(NEW.key, ':', 1));
      END IF;
      RETURN NULL;
    END $$
    """

    execute """
    CREATE TRIGGER search_embedding_epoch AFTER INSERT OR UPDATE OR DELETE ON search_dependency_epochs
    FOR EACH ROW EXECUTE FUNCTION search_embedding_epoch()
    """

    execute """
    CREATE FUNCTION search_embedding_version() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM search_embedding_change(d.resource, d, OLD.id) FROM search_documents d
      WHERE d.active_version_id=NEW.id;
      RETURN NULL;
    END $$
    """

    execute """
    CREATE TRIGGER search_embedding_version AFTER UPDATE OF dependencies, retrievable, definition_version
    ON search_document_versions FOR EACH ROW EXECUTE FUNCTION search_embedding_version()
    """

    execute """
    CREATE FUNCTION search_embedding_publish() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF OLD.resource IS NOT NULL AND OLD.resource IS DISTINCT FROM NEW.resource THEN
        PERFORM search_embedding_change(OLD.resource);
      END IF;
      IF NEW.resource IS NOT NULL THEN
        PERFORM search_embedding_change(NEW.resource, NEW, OLD.active_version_id);
      END IF;

      IF NEW.active_version_id IS DISTINCT FROM OLD.active_version_id AND NOT NEW.deleted
         AND OLD.account_id IS NOT DISTINCT FROM NEW.account_id THEN
        INSERT INTO search_embeddings(model_id,chunk_id,embedding)
        SELECT e.model_id, n.id, e.embedding FROM search_chunks n
        JOIN search_chunks o ON o.version_id = OLD.active_version_id AND o.content_hash = n.content_hash
          AND o.text = n.text AND o.section IS NOT DISTINCT FROM n.section
        JOIN search_document_versions v ON v.id = n.version_id
        JOIN search_document_versions p ON p.id = o.version_id AND p.title IS NOT DISTINCT FROM v.title
        JOIN search_embeddings e ON e.chunk_id = o.id
        JOIN search_embedding_models m ON m.id = e.model_id AND m.state IN ('active','staged')
        WHERE n.version_id = NEW.active_version_id ON CONFLICT DO NOTHING;
      END IF;
      RETURN NEW;
    END $$
    """

    execute """
    CREATE TRIGGER search_embedding_publish AFTER INSERT OR DELETE OR UPDATE OF
      resource, account_id, requested_generation, satisfied_generation, active_version_id, deleted
    ON search_documents
    FOR EACH ROW EXECUTE FUNCTION search_embedding_publish()
    """
  end

  def down do
    execute "DROP TRIGGER search_embedding_publish ON search_documents"
    execute "DROP FUNCTION search_embedding_publish()"
    execute "DROP TRIGGER search_embedding_version ON search_document_versions"
    execute "DROP FUNCTION search_embedding_version()"
    execute "DROP TRIGGER search_embedding_epoch ON search_dependency_epochs"
    execute "DROP FUNCTION search_embedding_epoch()"
    execute "DROP FUNCTION search_embedding_change(text,search_documents,bigint)"
    execute "DROP TABLE search_embedding_changes, search_embeddings, search_embedding_models"
  end
end
