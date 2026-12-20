defmodule GoodBase.Repo.Migrations.CreateDataMigrations do
  use Ecto.Migration
  @now fragment("clock_timestamp()")
  def change do
    create table(:data_migration_deployments) do
      add :environment, :text, null: false
      add :generation, :bigint, null: false
      add :deployment_id, :text, null: false
      add :digest, :text, null: false
      add :plugin_fingerprint, :text, null: false
      add :build_id, :text, null: false
      add :plan_digest, :text, null: false
      add :inserted_at, :timestamptz, null: false, default: @now
    end

    create unique_index(:data_migration_deployments, [:environment, :generation])
    create unique_index(:data_migration_deployments, [:environment, :deployment_id])

    create table(:data_migration_receipts, primary_key: false) do
      add :deployment_id, references(:data_migration_deployments), primary_key: true
      add :phase, :text, primary_key: true
      add :completed, :integer, null: false
      add :inserted_at, :timestamptz, null: false, default: @now
    end

    create table(:data_migration_definitions) do
      add :owner, :text, null: false
      add :version, :bigint, null: false
      add :checksum, :text, null: false
      add :policy, :text, null: false
      add :phase, :text, null: false
      add :inserted_at, :timestamptz, null: false, default: @now
    end

    create unique_index(:data_migration_definitions, [:owner, :version])

    create table(:data_migration_runs, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :definition_id, references(:data_migration_definitions, on_delete: :delete_all),
        null: false

      add :deployment_id, references(:data_migration_deployments), null: false
      add :execution_key, :text, null: false
      add :desired_digest, :text
      add :desired_revision, :bigint
      add :status, :text, null: false
      add :revision, :bigint, null: false
      add :attempts, :integer, null: false, default: 0
      add :next_retry_at, :timestamptz
      add :cursor, :map
      add :progress, :bigint, null: false, default: 0
      add :total, :bigint
      add :token, :bigint, null: false, default: 0
      add :lease_expires_at, :timestamptz
      add :error_code, :text
      timestamps(type: :timestamptz, default: @now)
    end

    create unique_index(:data_migration_runs, [:definition_id, :execution_key])
    create index(:data_migration_runs, [:status, :next_retry_at])
    create index(:data_migration_runs, [:lease_expires_at], where: "status = 'running'")
    create index(:data_migration_runs, [:definition_id, :desired_revision])

    create table(:data_migration_events) do
      add :run_id, references(:data_migration_runs, type: :uuid, on_delete: :delete_all),
        null: false

      add :deployment_id, references(:data_migration_deployments), null: false
      add :revision, :bigint, null: false
      add :action, :text, null: false
      add :actor_id, :uuid
      add :status, :text, null: false
      add :error_code, :text
      add :inserted_at, :timestamptz, null: false, default: @now
    end

    create unique_index(:data_migration_events, [:run_id, :revision])

    create table(:data_migration_approvals) do
      add :run_id, references(:data_migration_runs, type: :uuid, on_delete: :delete_all),
        null: false

      add :revision, :bigint, null: false
      add :action, :text, null: false
      add :actor_id, :uuid, null: false
      add :approved_at, :timestamptz, null: false, default: @now
      add :expires_at, :timestamptz, null: false
      add :revoked_at, :timestamptz
      add :input_digest, :text, null: false
      add :financial, :boolean, null: false, default: false
      add :fence_revision, :bigint
      add :journal_watermark, :text
    end

    create unique_index(:data_migration_approvals, [:run_id, :revision])

    create constraint(:data_migration_approvals, :valid_approval,
             check:
               "revision > 0 AND expires_at > approved_at AND (NOT financial OR (fence_revision IS NOT NULL AND journal_watermark IS NOT NULL))"
           )

    create table(:data_migration_effects, primary_key: false) do
      add :id, :text, primary_key: true

      add :run_id, references(:data_migration_runs, type: :uuid, on_delete: :delete_all),
        null: false

      add :stable_key, :text, null: false
      add :owner_token, :bigint, null: false
      add :attempt, :integer, null: false, default: 0
      add :state, :text, null: false
      add :evidence, :text
      timestamps(type: :timestamptz, default: @now)
    end

    create unique_index(:data_migration_effects, [:run_id, :stable_key])

    create unique_index(:data_migration_effects, [:run_id],
             where: "state <> 'confirmed'",
             name: :one_unresolved_effect
           )

    execute """
            CREATE FUNCTION guard_data_migration_history() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
              IF TG_OP = 'DELETE' AND NOT EXISTS (SELECT FROM data_migration_runs WHERE id = OLD.run_id) THEN
                RETURN OLD;
              END IF;
              IF TG_TABLE_NAME = 'data_migration_approvals' AND TG_OP = 'UPDATE' THEN
                IF OLD.revoked_at IS NULL AND NEW.revoked_at IS NOT NULL
                   AND (to_jsonb(OLD) - 'revoked_at') = (to_jsonb(NEW) - 'revoked_at') THEN
                  RETURN NEW;
                END IF;
              END IF;
              RAISE EXCEPTION 'Migration history is immutable';
            END;
            $$
            """,
            "DROP FUNCTION guard_data_migration_history()"

    for table <- ~w(data_migration_events data_migration_approvals) do
      execute """
              CREATE TRIGGER preserve_history BEFORE UPDATE OR DELETE ON #{table}
              FOR EACH ROW EXECUTE FUNCTION guard_data_migration_history()
              """,
              "DROP TRIGGER preserve_history ON #{table}"
    end
  end
end
