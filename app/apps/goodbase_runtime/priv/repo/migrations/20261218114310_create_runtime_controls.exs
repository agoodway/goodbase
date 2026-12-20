defmodule GoodBase.Repo.Migrations.CreateRuntimeControls do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE runtime_policy_pins (
      deployment varchar(96) PRIMARY KEY CHECK (deployment ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      generation bigint NOT NULL CHECK (generation > 0),
      digest text NOT NULL CHECK (digest ~ '^[0-9a-f]{64}$'),
      enabled boolean NOT NULL DEFAULT false
    )
    """)

    execute("""
    CREATE TABLE runtime_nodes (
      deployment varchar(96) NOT NULL CHECK (deployment ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      account_id uuid NOT NULL,
      runtime_id text NOT NULL CHECK (runtime_id ~ '^ri_[0-9a-f]{32}$'),
      generation bigint NOT NULL CHECK (generation > 0),
      digest text NOT NULL CHECK (digest ~ '^[0-9a-f]{64}$'),
      release_id varchar(96) NOT NULL CHECK (release_id ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      schema_version varchar(96) NOT NULL,
      projection varchar(96) NOT NULL,
      last_seen_at timestamp NOT NULL,
      expires_at timestamp NOT NULL,
      PRIMARY KEY (deployment, account_id, runtime_id),
      CHECK (expires_at > last_seen_at AND expires_at <= last_seen_at + interval '15 seconds')
    )
    """)

    create(index(:runtime_nodes, [:expires_at]))

    execute("""
    CREATE TABLE runtime_quotas (
      id uuid PRIMARY KEY,
      deployment varchar(96) NOT NULL CHECK (deployment ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      account_id uuid,
      grant_id uuid,
      metric text NOT NULL,
      rule_id varchar(96) CHECK (rule_id ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      action varchar(96) CHECK (action ~ '^[A-Za-z0-9][A-Za-z0-9_.-]*$'),
      reason varchar(96) CHECK (reason ~ '^[a-z][a-z0-9_]*$'),
      window_start timestamp,
      expires_at timestamp,
      count bigint NOT NULL DEFAULT 0 CHECK (count >= 0),
      bytes bigint NOT NULL DEFAULT 0 CHECK (bytes >= 0),
      CHECK (metric IN ('reads','captures','storage','concurrent_reads','cooldown','drops')),
      CHECK (account_id IS NOT NULL OR (metric IN ('reads','captures','storage') AND grant_id IS NULL)),
      CHECK (grant_id IS NULL OR metric = 'reads'),
      CHECK ((rule_id IS NOT NULL) = (metric IN ('cooldown','drops'))),
      CHECK ((reason IS NOT NULL) = (metric = 'drops')),
      CHECK (action IS NULL OR metric = 'cooldown'),
      CHECK (metric = 'storage' OR bytes = 0),
      CHECK ((metric = 'storage' AND window_start IS NULL AND expires_at IS NULL) OR
             (metric <> 'storage' AND window_start IS NOT NULL AND expires_at IS NOT NULL
              AND expires_at > window_start))
    )
    """)

    create(
      unique_index(:runtime_quotas, [:deployment, :metric],
        name: :runtime_deployment_budget,
        where: "account_id IS NULL"
      )
    )

    create(
      unique_index(:runtime_quotas, [:deployment, :account_id, :metric],
        name: :runtime_account_budget,
        where: "grant_id IS NULL AND rule_id IS NULL"
      )
    )

    create(
      unique_index(:runtime_quotas, [:deployment, :account_id, :grant_id],
        name: :runtime_grant_budget,
        where: "grant_id IS NOT NULL"
      )
    )

    create(
      unique_index(:runtime_quotas, [:deployment, :account_id, :rule_id, "COALESCE(action, '')"],
        name: :runtime_cooldown,
        where: "metric = 'cooldown'"
      )
    )

    create(
      unique_index(:runtime_quotas, [:deployment, :account_id, :rule_id, :reason],
        name: :runtime_drop_bucket,
        where: "metric = 'drops'"
      )
    )

    create(index(:runtime_quotas, [:expires_at]))
  end

  def down do
    drop(table(:runtime_quotas))
    drop(table(:runtime_nodes))
    drop(table(:runtime_policy_pins))
  end
end
