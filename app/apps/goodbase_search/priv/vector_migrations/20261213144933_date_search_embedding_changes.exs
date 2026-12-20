defmodule GoodBase.Repo.Migrations.DateSearchEmbeddingChanges do
  use Ecto.Migration

  def change do
    alter table(:search_embedding_changes) do
      add :recorded_at, :timestamptz, null: false, default: fragment("statement_timestamp()")
    end
  end
end
