defmodule GoodBase.Repo.Migrations.ApproveRuntimeLogins do
  use Ecto.Migration

  # Each constraint swap is one statement, so every row is always checked. NOT
  # VALID avoids scanning the ledger under its lock. The next migration validates.
  def up do
    # Stay below the ledger's 500 ms write timeout. Rerun after lock contention.
    execute("SET LOCAL lock_timeout = '250ms'")

    execute("""
    CREATE TABLE runtime_approvals (
      grant_id uuid NOT NULL,
      account_id uuid NOT NULL,
      approved_by uuid NOT NULL,
      approved_at timestamp(0) NOT NULL,
      expires_at timestamp(0) NOT NULL,
      PRIMARY KEY (grant_id, account_id),
      CONSTRAINT runtime_approval_window CHECK (
        expires_at > approved_at AND expires_at <= approved_at + interval '1 hour')
    )
    """)

    execute("REVOKE ALL ON runtime_approvals FROM PUBLIC")

    # member_id stays for reads recorded before superadmins became the only readers.
    execute("ALTER TABLE runtime_access_events ADD COLUMN IF NOT EXISTS user_id uuid")

    execute("""
    ALTER TABLE runtime_access_events
      DROP CONSTRAINT runtime_event_scope,
      ADD CONSTRAINT runtime_event_scope CHECK (
        CASE
        WHEN actor IS NULL THEN
          num_nonnulls(deployment, account_id, generation, grant_id, member_id, user_id, rule_id,
                       purpose, runtime_id, incident_id, observation_id, gap_codes, bytes,
                       elapsed_us, count) = 0
          AND disposition IN ('attempt','denied','failed','interrupted')
        WHEN actor = 'system' THEN
          deployment IS NOT NULL AND generation IS NOT NULL AND
          grant_id IS NULL AND member_id IS NULL AND user_id IS NULL AND purpose IS NULL AND
          (operation IN ('policy_activated','policy_disabled') OR
            (account_id IS NOT NULL AND (operation = 'purged' OR rule_id IS NOT NULL)))
        WHEN operation IN ('login_approved','login_revoked') THEN
          actor = 'human' AND
          num_nonnulls(deployment, account_id, generation, grant_id, user_id) = 5 AND
          num_nonnulls(member_id, rule_id, purpose, runtime_id, incident_id, observation_id,
                       gap_codes, bytes, elapsed_us, count) = 0
        ELSE
          num_nonnulls(deployment, account_id, generation, purpose) = 4 AND rule_id IS NULL AND
          num_nonnulls(member_id, user_id) = 1 AND
          (grant_id IS NOT NULL OR (actor = 'human' AND user_id IS NOT NULL))
        END
      ) NOT VALID,
      DROP CONSTRAINT runtime_event_outcome,
      ADD CONSTRAINT runtime_event_outcome CHECK (
        CASE
        WHEN actor = 'system' THEN reason IS NULL AND (
          (operation IN ('policy_activated','policy_disabled','reserved','sealed','abandoned','purged','drops')
            AND disposition = 'complete') OR
          (operation = 'attachment' AND disposition IN
            ('off','unavailable','pending','linked','unmatched','failed','removed')))
        WHEN operation IN ('login_approved','login_revoked') THEN
          reason IS NULL AND disposition = 'complete'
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
  end

  # The ledger is append-only, so its wider checks stay for the rows they admitted.
  def down, do: execute("DROP TABLE runtime_approvals")
end
