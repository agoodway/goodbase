defmodule GoodBase.Repo.Migrations.ValidateRuntimeOperationExamples do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    execute("ALTER TABLE runtime_access_events VALIDATE CONSTRAINT runtime_event_outcome")

    execute(
      "ALTER TABLE runtime_ingress_denials VALIDATE CONSTRAINT runtime_ingress_denials_operation_check"
    )
  end

  def down, do: :ok
end
