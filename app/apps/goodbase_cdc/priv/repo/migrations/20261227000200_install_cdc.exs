defmodule GoodBase.CDC.Install do
  @moduledoc """
  Installs the CDC stream, receipt, work queue, gap/audit, and trigger tables
  plus binding-immutability triggers.
  """
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE cdc_streams (
      stream text PRIMARY KEY, source jsonb NOT NULL, initial_point pg_lsn NOT NULL,
      registered_at timestamptz NOT NULL DEFAULT now())
    """)

    execute("""
    CREATE TABLE cdc_receipts (
      stream text REFERENCES cdc_streams, lsn pg_lsn, shape bytea NOT NULL,
      excluded integer NOT NULL DEFAULT 0, captured_at timestamptz NOT NULL DEFAULT now(),
      PRIMARY KEY(stream,lsn))
    """)

    execute("""
    CREATE TABLE cdc_changes (
      stream text, lsn pg_lsn, ordinal integer, metadata jsonb NOT NULL,
      PRIMARY KEY(stream,lsn,ordinal),
      FOREIGN KEY(stream,lsn) REFERENCES cdc_receipts)
    """)

    execute("""
    CREATE TABLE cdc_work (
      id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      stream text NOT NULL, lsn pg_lsn NOT NULL, ordinal integer NOT NULL,
      destination text NOT NULL, account_id uuid NOT NULL,
      adapter text NOT NULL, revision bytea NOT NULL, route jsonb NOT NULL, fields jsonb NOT NULL,
      ordering_key bytea, state text NOT NULL DEFAULT 'pending', attempts integer NOT NULL DEFAULT 0,
      due timestamptz NOT NULL DEFAULT now(), created_at timestamptz NOT NULL DEFAULT now(),
      finished_at timestamptz, result text, failure text,
      UNIQUE(stream,lsn,ordinal,destination,account_id),
      FOREIGN KEY(stream,lsn,ordinal) REFERENCES cdc_changes ON DELETE CASCADE)
    """)

    execute("CREATE INDEX cdc_latest ON cdc_receipts(stream,captured_at DESC)")
    execute("CREATE INDEX cdc_failed ON cdc_work(account_id,id) WHERE state='quarantined'")
    execute("CREATE INDEX cdc_due ON cdc_work(state,due,id)")

    execute(
      "CREATE INDEX cdc_heads ON cdc_work(stream,destination,account_id,ordering_key,lsn,ordinal) WHERE finished_at IS NULL"
    )

    execute("""
    CREATE TABLE cdc_gaps (
      id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, stream text REFERENCES cdc_streams,
      first_missing pg_lsn, last_missing pg_lsn, opened_at timestamptz DEFAULT now(), closed_at timestamptz)
    """)

    execute("""
    CREATE TABLE cdc_recovery (
      gap bigint REFERENCES cdc_gaps, destination text, relation text, operation text,
      strategy text NOT NULL, outcome text, PRIMARY KEY(gap,destination,relation,operation))
    """)

    execute("""
    CREATE TABLE cdc_audit (
      id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, actor uuid NOT NULL,
      action text NOT NULL, target jsonb NOT NULL, reason text NOT NULL,
      outcome text NOT NULL, recorded_at timestamptz DEFAULT now())
    """)

    execute """
    CREATE TABLE cdc_trigger_versions (
      rule text, version integer, digest bytea NOT NULL, PRIMARY KEY(rule,version))
    """

    execute """
    CREATE TABLE cdc_trigger_grants (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(), stream text NOT NULL REFERENCES cdc_streams,
      account_id uuid NOT NULL, rule text NOT NULL, version integer NOT NULL,
      membership uuid, executor uuid, service_account_id uuid, service_generation bigint,
      generation bigint GENERATED ALWAYS AS IDENTITY,
      grantor uuid NOT NULL, boundary pg_lsn, revoked_at timestamptz, gap bigint NOT NULL,
      FOREIGN KEY(rule,version) REFERENCES cdc_trigger_versions,
      CONSTRAINT cdc_executor CHECK (
        (membership IS NOT NULL AND executor IS NOT NULL AND service_account_id IS NULL AND service_generation IS NULL)
        OR (membership IS NULL AND executor IS NULL AND service_account_id IS NOT NULL
          AND service_generation IS NOT NULL AND service_generation > 0)))
    """

    execute "CREATE UNIQUE INDEX cdc_one_grant ON cdc_trigger_grants(stream,account_id,rule) WHERE revoked_at IS NULL"

    execute """
    CREATE TABLE cdc_trigger_markers (
      account_id uuid NOT NULL, id uuid NOT NULL REFERENCES cdc_trigger_grants, PRIMARY KEY(account_id,id))
    """

    execute """
    CREATE TABLE cdc_trigger_decisions (
      id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      stream text NOT NULL, lsn pg_lsn NOT NULL, ordinal integer NOT NULL, account_id uuid NOT NULL,
      result jsonb NOT NULL, UNIQUE(stream,lsn,ordinal,account_id),
      FOREIGN KEY(stream,lsn) REFERENCES cdc_receipts)
    """

    execute """
    CREATE TABLE cdc_trigger_backfills (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(), grant_id uuid NOT NULL REFERENCES cdc_trigger_grants,
      membership uuid NOT NULL, requester uuid NOT NULL, cursor_value text, processed int NOT NULL DEFAULT 0,
      state text NOT NULL DEFAULT 'scanning', due timestamptz NOT NULL DEFAULT now(),
      expires timestamptz NOT NULL DEFAULT now()+interval '24 hours')
    """

    execute "CREATE UNIQUE INDEX cdc_one_scan ON cdc_trigger_backfills(grant_id) WHERE state='scanning'"

    execute """
    CREATE TABLE cdc_trigger_intents (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(), decision bigint REFERENCES cdc_trigger_decisions,
      backfill uuid REFERENCES cdc_trigger_backfills, CHECK(num_nonnulls(decision,backfill)=1),
      grant_id uuid NOT NULL REFERENCES cdc_trigger_grants, account_id uuid NOT NULL,
      rule text NOT NULL, version integer NOT NULL, input jsonb, serial bytea,
      occurred_at timestamptz NOT NULL, state text NOT NULL DEFAULT 'pending',
      due timestamptz NOT NULL DEFAULT now(), failures integer NOT NULL DEFAULT 0,
      attempt integer NOT NULL DEFAULT 0, UNIQUE(decision,rule,version))
    """

    execute "CREATE INDEX cdc_trigger_due ON cdc_trigger_intents(state,due,account_id)"

    execute "CREATE UNIQUE INDEX cdc_trigger_slot ON cdc_trigger_intents(account_id,rule,serial) WHERE state IN ('running','investigate')"

    execute "CREATE INDEX cdc_summary_inputs ON cdc_trigger_intents(account_id,rule) WHERE input IS NOT NULL"

    execute """
    CREATE TABLE cdc_trigger_executions (
      id uuid PRIMARY KEY, intent uuid NOT NULL REFERENCES cdc_trigger_intents,
      attempt integer NOT NULL, expected_steps int NOT NULL, run_id uuid UNIQUE NOT NULL, outcome text, settled_at timestamptz,
      started_at timestamptz NOT NULL DEFAULT now(), UNIQUE(intent,attempt))
    """

    execute """
    CREATE TABLE cdc_trigger_effects (
      intent uuid REFERENCES cdc_trigger_intents, step text, effect_key bytea UNIQUE NOT NULL, PRIMARY KEY(intent,step))
    """

    execute """
    CREATE TABLE cdc_trigger_duplicates (
      intent uuid REFERENCES cdc_trigger_intents, step text, PRIMARY KEY(intent,step))
    """

    execute """
    CREATE TABLE cdc_trigger_breakers (
      rule text PRIMARY KEY, window_start timestamptz NOT NULL DEFAULT now(), starts int NOT NULL DEFAULT 1, paused boolean NOT NULL DEFAULT false)
    """

    execute """
    CREATE TABLE cdc_trigger_events (
      id uuid PRIMARY KEY, account_id uuid NOT NULL REFERENCES accounts ON DELETE CASCADE,
      grant_id uuid NOT NULL REFERENCES cdc_trigger_grants, action text NOT NULL,
      actor text NOT NULL, details jsonb NOT NULL, inserted_at timestamptz NOT NULL DEFAULT now())
    """

    execute "CREATE INDEX cdc_trigger_history ON cdc_trigger_events(account_id,grant_id,inserted_at)"

    execute """
    CREATE FUNCTION cdc_preserve_binding() RETURNS trigger LANGUAGE plpgsql AS $$
    DECLARE field text;
    BEGIN
      FOREACH field IN ARRAY TG_ARGV LOOP
        IF to_jsonb(NEW)->field IS DISTINCT FROM to_jsonb(OLD)->field THEN
          RAISE EXCEPTION 'immutable CDC binding';
        END IF;
      END LOOP;
      RETURN NEW;
    END $$
    """

    for {table, fields} <- [
          grants:
            ~w(id stream account_id rule version membership executor service_account_id service_generation generation grantor gap),
          intents: ~w(id grant_id account_id rule version decision backfill),
          executions: ~w(id intent attempt run_id),
          backfills: ~w(id grant_id membership requester)
        ] do
      args = Enum.map_join(fields, ",", &"'#{&1}'")

      execute """
      CREATE TRIGGER cdc_binding BEFORE UPDATE OF #{Enum.join(fields, ",")} ON cdc_trigger_#{table}
      FOR EACH ROW EXECUTE FUNCTION cdc_preserve_binding(#{args})
      """
    end
  end

  def down do
    execute "DROP FUNCTION cdc_preserve_binding() CASCADE"

    execute """
    DROP TABLE
      cdc_trigger_events,
      cdc_trigger_breakers,
      cdc_trigger_duplicates,
      cdc_trigger_effects,
      cdc_trigger_executions,
      cdc_trigger_intents,
      cdc_trigger_backfills,
      cdc_trigger_decisions,
      cdc_trigger_markers,
      cdc_trigger_grants,
      cdc_trigger_versions,
      cdc_audit,
      cdc_recovery,
      cdc_gaps,
      cdc_work,
      cdc_changes,
      cdc_receipts,
      cdc_streams
    """
  end
end
