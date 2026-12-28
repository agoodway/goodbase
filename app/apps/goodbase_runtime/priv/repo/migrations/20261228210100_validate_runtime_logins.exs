defmodule GoodBase.Repo.Migrations.ValidateRuntimeLogins do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    execute("ALTER TABLE runtime_access_events VALIDATE CONSTRAINT runtime_event_scope")
    execute("ALTER TABLE runtime_access_events VALIDATE CONSTRAINT runtime_event_outcome")
  end

  def down, do: :ok
end
