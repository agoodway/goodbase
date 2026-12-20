defmodule GoodBase.Repo.Migrations.CreateIssuesIncidentKeys do
  use Ecto.Migration

  def change do
    create table(:issues_failure_refs, primary_key: false) do
      add :deployment, :string, size: 96, primary_key: true
      add :account_id, :binary_id, primary_key: true
      add :failure_key, :binary, primary_key: true

      add :occurrence_id,
          references(:issues_occurrences, type: :binary_id, on_delete: :nilify_all)

      add :expires_at, :timestamptz,
        null: false,
        default: fragment("clock_timestamp() + interval '60 seconds'")
    end

    create index(:issues_failure_refs, [:deployment, :expires_at])
    create index(:issues_failure_refs, [:occurrence_id])

    create table(:issues_incident_receipts, primary_key: false) do
      add :deployment, :string, size: 96, primary_key: true
      add :account_id, :binary_id, primary_key: true
      add :incident_key, :binary, primary_key: true
      add :request_key, :binary, null: false

      add :occurrence_id,
          references(:issues_occurrences, type: :binary_id, on_delete: :nilify_all)

      add :performance, :boolean, null: false

      add :expires_at, :timestamptz,
        null: false,
        default: fragment("clock_timestamp() + interval '24 hours'")
    end

    create unique_index(:issues_incident_receipts, [:occurrence_id])
    create index(:issues_incident_receipts, [:expires_at])
    create index(:issues_failure_refs, [:expires_at])
  end
end
