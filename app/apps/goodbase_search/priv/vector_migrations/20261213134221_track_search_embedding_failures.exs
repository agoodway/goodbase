defmodule GoodBase.Repo.Migrations.TrackSearchEmbeddingFailures do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE search_embedding_failures (
      model_id text NOT NULL REFERENCES search_embedding_models ON DELETE CASCADE,
      chunk_id bigint NOT NULL REFERENCES search_chunks ON DELETE CASCADE,
      attempts smallint NOT NULL CHECK (attempts BETWEEN 1 AND 3),
      PRIMARY KEY (model_id,chunk_id)
    )
    """

    execute "CREATE INDEX search_embedding_failures_chunk ON search_embedding_failures(chunk_id)"
  end

  def down do
    execute "DROP TABLE search_embedding_failures"
  end
end
