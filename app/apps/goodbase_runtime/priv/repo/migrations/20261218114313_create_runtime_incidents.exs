defmodule GoodBase.Repo.Migrations.CreateRuntimeIncidents do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE runtime_incidents (
      id text PRIMARY KEY CHECK (id ~ '^inc_[0-9a-f]{32}$'),
      deployment varchar(96) NOT NULL CHECK (deployment ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      account_id uuid NOT NULL,
      generation bigint NOT NULL CHECK (generation > 0),
      runtime_id text NOT NULL CHECK (runtime_id ~ '^ri_[0-9a-f]{32}$'),
      release_id varchar(96) NOT NULL CHECK (release_id ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      epoch varchar(96) NOT NULL CHECK (epoch ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      root_id text NOT NULL CHECK (root_id ~ '^root_[0-9a-f]{32}$'),
      rule_id varchar(96) NOT NULL CHECK (rule_id ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      action varchar(96) CHECK (action ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      observation_id text NOT NULL CHECK (observation_id ~ '^obs_[0-9a-f]{32}_[0-9a-f]{32}$'),
      trigger_event_id text NOT NULL CHECK (trigger_event_id ~ '^ev_[0-9a-f]{32}$'),
      link text NOT NULL CHECK (link IN ('off','existing','local_performance')),
      triggered_at timestamp NOT NULL,
      expires_at timestamp NOT NULL,
      state text NOT NULL,
      reserved_at timestamp NOT NULL,
      pending_until timestamp,
      reserved_bytes integer CHECK (reserved_bytes BETWEEN 1 AND 49152),
      sealed_at timestamp,
      schema_version varchar(96) NOT NULL,
      projection varchar(96) NOT NULL,
      encoded_bytes integer CHECK (encoded_bytes BETWEEN 1 AND 49152),
      evidence json,
      CONSTRAINT runtime_trigger_claim UNIQUE (deployment, account_id, rule_id, observation_id, trigger_event_id),
      UNIQUE (deployment, account_id, id, state),
      CHECK (link <> 'local_performance' OR action IS NOT NULL),
      CHECK (expires_at > triggered_at AND expires_at <= triggered_at + interval '24 hours'),
      CHECK (pending_until > reserved_at AND pending_until <= reserved_at + interval '15 seconds'),
      CHECK (sealed_at >= reserved_at AND sealed_at < expires_at),
      CHECK (json_typeof(evidence) = 'object' AND octet_length(evidence::text) = encoded_bytes),
      CONSTRAINT runtime_incident_shape CHECK (
        state IN ('pending','sealed','abandoned') AND
        (state = 'pending') = (pending_until IS NOT NULL) AND
        (state = 'pending') = (reserved_bytes IS NOT NULL) AND
        (state = 'sealed') = (sealed_at IS NOT NULL) AND
        (state = 'sealed') = (encoded_bytes IS NOT NULL) AND
        (state = 'sealed') = (evidence IS NOT NULL)
      )
    )
    """)

    create(
      index(:runtime_incidents, [:deployment, :account_id, :sealed_at, :id],
        name: :runtime_sealed_page,
        where: "state = 'sealed'"
      )
    )

    create(index(:runtime_incidents, [:expires_at]))
    create(index(:runtime_incidents, [:pending_until], where: "state = 'pending'"))

    execute("""
    CREATE FUNCTION runtime_guard_claim() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP = 'INSERT' AND NEW.state = 'pending' THEN
        RETURN NEW;
      END IF;
      IF TG_OP = 'INSERT' OR OLD.state <> 'pending' OR NEW.state NOT IN ('sealed','abandoned')
         OR NEW.encoded_bytes > OLD.reserved_bytes OR NEW.sealed_at >= OLD.pending_until
         OR (NEW.id, NEW.deployment, NEW.account_id, NEW.generation, NEW.runtime_id,
             NEW.release_id, NEW.epoch, NEW.root_id, NEW.rule_id, NEW.action, NEW.observation_id,
             NEW.trigger_event_id, NEW.link, NEW.triggered_at, NEW.expires_at, NEW.reserved_at,
             NEW.schema_version, NEW.projection)
            IS DISTINCT FROM
            (OLD.id, OLD.deployment, OLD.account_id, OLD.generation, OLD.runtime_id,
             OLD.release_id, OLD.epoch, OLD.root_id, OLD.rule_id, OLD.action, OLD.observation_id,
             OLD.trigger_event_id, OLD.link, OLD.triggered_at, OLD.expires_at, OLD.reserved_at,
             OLD.schema_version, OLD.projection)
      THEN
        RAISE EXCEPTION 'invalid Runtime claim transition' USING ERRCODE = '23514', CONSTRAINT = 'runtime_claim_transition';
      END IF;
      RETURN NEW;
    END;
    $$
    """)

    execute("""
    CREATE TRIGGER runtime_claim_transition BEFORE INSERT OR UPDATE ON runtime_incidents
    FOR EACH ROW EXECUTE FUNCTION runtime_guard_claim()
    """)

    execute("""
    CREATE TABLE runtime_incident_links (
      incident_id text PRIMARY KEY,
      deployment varchar(96) NOT NULL,
      account_id uuid NOT NULL,
      incident_state text NOT NULL DEFAULT 'sealed' CHECK (incident_state = 'sealed'),
      sink varchar(96) NOT NULL CHECK (sink ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      state text NOT NULL CHECK (state IN ('off','unavailable','pending','linked','unmatched','failed','removed')),
      external_id uuid,
      attempts integer NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 4),
      due_at timestamp,
      CHECK ((state = 'pending') = (due_at IS NOT NULL)),
      CHECK ((state = 'linked') = (external_id IS NOT NULL)),
      FOREIGN KEY (deployment, account_id, incident_id, incident_state)
        REFERENCES runtime_incidents(deployment, account_id, id, state) ON DELETE CASCADE
    )
    """)

    create(
      index(:runtime_incident_links, [:deployment, :account_id, :sink, :external_id],
        name: :runtime_reverse_link,
        where: "state = 'linked'"
      )
    )

    create(index(:runtime_incident_links, [:due_at], where: "state = 'pending'"))
  end

  def down do
    drop(table(:runtime_incident_links))
    drop(table(:runtime_incidents))
    execute("DROP FUNCTION runtime_guard_claim()")
  end
end
