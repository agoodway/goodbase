defmodule GoodBase.Repo.Migrations.AllowRuntimeOperationExamples do
  use Ecto.Migration

  # Each swap is one statement, so every row is always checked. NOT VALID avoids
  # scanning the ledger under its exclusive lock. The next migration validates.
  def up do
    # Stay below the ledger's 500 ms write timeout. Rerun after lock contention.
    execute("SET LOCAL lock_timeout = '250ms'")

    execute("""
    ALTER TABLE runtime_access_events
      DROP CONSTRAINT runtime_event_outcome,
      ADD CONSTRAINT runtime_event_outcome CHECK (
        CASE
        WHEN actor = 'system' THEN reason IS NULL AND (
          (operation IN ('policy_activated','policy_disabled','reserved','sealed','abandoned','purged','drops')
            AND disposition = 'complete') OR
          (operation = 'attachment' AND disposition IN
            ('off','unavailable','pending','linked','unmatched','failed','removed')))
        ELSE operation IN ('nodes','observations','observation','incidents','incident','operation_examples') AND (
          (reason IS NULL AND disposition IN ('attempt','complete','partial')) OR
          (reason IS NOT NULL AND (
            (disposition = 'denied' AND reason IN
              ('unauthenticated','forbidden','invalid_request','rate_limited','not_found')) OR
            (disposition = 'failed' AND reason IN ('policy_unavailable','audit_unavailable',
              'store_unavailable','node_unavailable','deadline','incompatible_version')) OR
            (disposition = 'interrupted' AND reason = 'interrupted'))))
        END
      ) NOT VALID
    """)

    execute("""
    ALTER TABLE runtime_ingress_denials
      DROP CONSTRAINT runtime_ingress_denials_operation_check,
      ADD CONSTRAINT runtime_ingress_denials_operation_check CHECK (
        operation IN ('nodes','observations','observation','incidents','incident','operation_examples')
      ) NOT VALID
    """)
  end

  # Older releases work with the wider checks. Narrowing them would strand
  # append-only rows and make reconciliation fail on their open attempts.
  def down, do: :ok
end
