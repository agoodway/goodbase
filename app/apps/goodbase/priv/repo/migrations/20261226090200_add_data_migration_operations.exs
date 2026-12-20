defmodule GoodBase.Repo.Migrations.AddDataMigrationOperations do
  use Ecto.Migration

  def change do
    alter table(:data_migration_events) do
      add :evidence_digest, :text
      add :effect_id, :text
    end

    create table(:data_migration_alerts, primary_key: false) do
      add :event_id, references(:data_migration_events, on_delete: :delete_all), primary_key: true
    end

    create index(:data_migration_events, [:id],
             where: "status IN ('failed','needs_review')",
             name: :migration_alert_candidates
           )
  end
end
