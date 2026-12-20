defmodule GoodBase.Repo.Migrations.BoundRuntimeAuditWork do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE runtime_ingress_denials (
      hour_utc timestamp NOT NULL DEFAULT date_trunc('hour', statement_timestamp() AT TIME ZONE 'UTC'),
      at timestamp NOT NULL DEFAULT (statement_timestamp() AT TIME ZONE 'UTC'),
      request_id text NOT NULL CHECK (request_id ~ '^req_[0-9a-f]{32}$'),
      operation text NOT NULL CHECK (operation IN ('nodes','observations','observation','incidents','incident')),
      reason text NOT NULL CHECK (reason IN ('unauthenticated','forbidden','invalid_request','rate_limited','store_unavailable')),
      PRIMARY KEY (hour_utc, operation, reason)
    )
    """)

    execute("REVOKE ALL ON runtime_ingress_denials FROM PUBLIC")

    execute(
      "CREATE TABLE runtime_audit_progress (singleton boolean PRIMARY KEY CHECK (singleton), through_at timestamp NOT NULL)"
    )

    execute(
      "INSERT INTO runtime_audit_progress VALUES (true, (now() AT TIME ZONE 'UTC') - interval '91 days')"
    )

    execute(
      "CREATE INDEX runtime_pending_attempts ON runtime_access_events (at, request_id) WHERE disposition = 'attempt'"
    )
  end

  def down do
    execute("DROP INDEX runtime_pending_attempts")
    drop(table(:runtime_audit_progress))
    drop(table(:runtime_ingress_denials))
  end
end
