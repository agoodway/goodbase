defmodule GoodBase.Repo.Migrations.IndexSearchEmbeddingRetention do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create index(:search_embedding_changes, [:resource, :recorded_at, :id], concurrently: true)
  end
end
