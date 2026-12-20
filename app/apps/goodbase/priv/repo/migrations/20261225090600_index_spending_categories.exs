defmodule GoodBase.Repo.Migrations.IndexSpendingCategories do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create index(:spending_calls, [:period, :category, :profile_id], concurrently: true)
    create index(:spending_executions, [:account_id, :operation], concurrently: true)
  end
end
