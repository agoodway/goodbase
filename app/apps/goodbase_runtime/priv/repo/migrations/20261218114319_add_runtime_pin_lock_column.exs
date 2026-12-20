defmodule GoodBase.Repo.Migrations.AddRuntimePinLockColumn do
  use Ecto.Migration

  def up do
    # The application role needs UPDATE privilege on one column for SELECT
    # FOR SHARE. This constant column grants no control over the policy.
    execute("""
    ALTER TABLE runtime_policy_pins ADD COLUMN lock_anchor boolean
      NOT NULL DEFAULT true CHECK (lock_anchor)
    """)
  end

  def down do
    execute("ALTER TABLE runtime_policy_pins DROP COLUMN lock_anchor")
  end
end
