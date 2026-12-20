defmodule GoodBase.Repo.Migrations.IndexScheduledSearchDocuments do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create_if_not_exists index(:search_documents, [:resource, :id], concurrently: true)
  end
end
