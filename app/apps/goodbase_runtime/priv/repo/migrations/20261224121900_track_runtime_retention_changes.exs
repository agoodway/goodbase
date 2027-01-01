defmodule GoodBase.Repo.Migrations.TrackRuntimeRetentionChanges do
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout = '2s'")

    execute("""
    ALTER TABLE runtime_policy_pins
      ADD COLUMN retention_seconds integer CHECK (retention_seconds BETWEEN 1 AND 86400),
      ADD COLUMN retention_uncertain_before timestamp DEFAULT (statement_timestamp() AT TIME ZONE 'UTC')
    """)

    execute(
      "ALTER TABLE runtime_policy_pins ALTER COLUMN retention_uncertain_before DROP DEFAULT"
    )
  end

  def down do
    execute(
      "ALTER TABLE runtime_policy_pins DROP COLUMN retention_seconds, DROP COLUMN retention_uncertain_before"
    )
  end
end
