defmodule GoodBase.Repo.Migrations.CreateRuntimeAccessEvents do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE runtime_access_events (
      at timestamp NOT NULL DEFAULT (statement_timestamp() AT TIME ZONE 'UTC'),
      request_id text NOT NULL CHECK (request_id ~ '^req_[0-9a-f]{32}$'),
      operation text NOT NULL,
      disposition text NOT NULL,
      reason text,
      deployment varchar(96) CHECK (deployment ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      account_id uuid,
      generation bigint CHECK (generation > 0),
      actor text CHECK (actor IN ('human','agent','system')),
      grant_id uuid,
      member_id uuid,
      rule_id varchar(96) CHECK (rule_id ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      purpose text CHECK (purpose IN ('incident','investigation','verification')),
      runtime_id text CHECK (runtime_id ~ '^ri_[0-9a-f]{32}$'),
      incident_id text CHECK (incident_id ~ '^inc_[0-9a-f]{32}$'),
      observation_id text CHECK (observation_id ~ '^obs_[0-9a-f]{32}_[0-9a-f]{32}$'),
      gap_codes text[] CHECK (cardinality(gap_codes) BETWEEN 1 AND 32 AND
        array_position(gap_codes, NULL) IS NULL AND
        array_to_string(gap_codes, ',') ~ '^[a-z][a-z0-9_]{0,95}(,[a-z][a-z0-9_]{0,95})*$'),
      bytes integer CHECK (bytes BETWEEN 0 AND 65536),
      elapsed_us bigint CHECK (elapsed_us >= 0),
      count bigint CHECK (count >= 0),
      PRIMARY KEY (at, request_id, operation, disposition),
      CONSTRAINT runtime_event_scope CHECK (
        CASE
        WHEN actor IS NULL THEN
          num_nonnulls(deployment, account_id, generation, grant_id, member_id, rule_id, purpose,
                       runtime_id, incident_id, observation_id, gap_codes, bytes, elapsed_us, count) = 0
          AND disposition IN ('attempt','denied','failed','interrupted')
        WHEN actor = 'system' THEN
          deployment IS NOT NULL AND generation IS NOT NULL AND
          grant_id IS NULL AND member_id IS NULL AND purpose IS NULL AND
          (operation IN ('policy_activated','policy_disabled') OR
            (account_id IS NOT NULL AND (operation = 'purged' OR rule_id IS NOT NULL)))
        ELSE
          deployment IS NOT NULL AND account_id IS NOT NULL AND generation IS NOT NULL AND
          grant_id IS NOT NULL AND member_id IS NOT NULL AND purpose IS NOT NULL AND rule_id IS NULL
        END
      ),
      CONSTRAINT runtime_event_outcome CHECK (
        CASE
        WHEN actor = 'system' THEN reason IS NULL AND (
          (operation IN ('policy_activated','policy_disabled','reserved','sealed','abandoned','purged','drops')
            AND disposition = 'complete') OR
          (operation = 'attachment' AND disposition IN
            ('off','unavailable','pending','linked','unmatched','failed','removed')))
        ELSE operation IN ('nodes','observations','observation','incidents','incident') AND (
          (reason IS NULL AND disposition IN ('attempt','complete','partial')) OR
          (reason IS NOT NULL AND (
            (disposition = 'denied' AND reason IN
              ('unauthenticated','forbidden','invalid_request','rate_limited','not_found')) OR
            (disposition = 'failed' AND reason IN ('policy_unavailable','audit_unavailable',
              'store_unavailable','node_unavailable','deadline','incompatible_version')) OR
            (disposition = 'interrupted' AND reason = 'interrupted'))))
        END
      )
    ) PARTITION BY RANGE (at)
    """)

    create(index(:runtime_access_events, [:request_id, :at]))
    create(index(:runtime_access_events, [:deployment, :account_id, :at]))

    execute("""
    CREATE FUNCTION runtime_reject_ledger_change() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'Runtime ledger is append-only' USING ERRCODE = '23514', CONSTRAINT = 'runtime_access_append_only';
    END;
    $$
    """)

    execute("""
    CREATE TRIGGER runtime_access_append_only BEFORE UPDATE OR DELETE ON runtime_access_events
    FOR EACH ROW EXECUTE FUNCTION runtime_reject_ledger_change()
    """)

    execute("REVOKE ALL ON runtime_access_events FROM PUBLIC")

    execute("""
    CREATE FUNCTION runtime_access_partition(day_utc date) RETURNS void
    LANGUAGE plpgsql SECURITY INVOKER AS $$
    BEGIN
      EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF runtime_access_events
                      FOR VALUES FROM (%L) TO (%L)',
                     'runtime_access_events_' || to_char(day_utc, 'YYYYMMDD'),
                     day_utc, day_utc + 1);
    END;
    $$
    """)

    execute("REVOKE ALL ON FUNCTION runtime_access_partition(date) FROM PUBLIC")

    execute(
      "SELECT runtime_access_partition((now() AT TIME ZONE 'UTC')::date + n) FROM generate_series(0,1) n"
    )
  end

  def down do
    execute("DROP FUNCTION runtime_access_partition(date)")
    drop(table(:runtime_access_events))
    execute("DROP FUNCTION runtime_reject_ledger_change()")
  end
end
