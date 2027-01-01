defmodule GoodBase.Repo.Migrations.IndexInactiveAccounts do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  # Every Runtime node asks for the accounts that are not active every two
  # seconds. This index holds only those, so active accounts add no work.
  def up do
    # An interrupted concurrent build leaves an invalid index behind.
    execute("DROP INDEX CONCURRENTLY IF EXISTS accounts_inactive_index")

    execute("""
    CREATE INDEX CONCURRENTLY accounts_inactive_index ON accounts (id) WHERE status <> 'active'
    """)
  end

  def down, do: execute("DROP INDEX CONCURRENTLY IF EXISTS accounts_inactive_index")
end
