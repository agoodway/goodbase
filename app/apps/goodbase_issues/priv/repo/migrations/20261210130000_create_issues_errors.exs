defmodule GoodBase.Repo.Migrations.CreateIssuesErrors do
  use Ecto.Migration

  def change do
    create table(:issues_errors, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :fingerprint, :string, size: 64, null: false
      add :source, :string, null: false, default: "server"
      add :kind, :string, null: false
      add :reason, :text, null: false
      add :source_line, :string, null: false, default: "-"
      add :source_function, :string, null: false, default: "-"
      add :status, :string, null: false, default: "unresolved"
      add :muted, :boolean, null: false, default: false
      add :occurrence_count, :integer, null: false, default: 1
      add :first_occurrence_at, :utc_datetime_usec, null: false
      add :last_occurrence_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:issues_errors, [:fingerprint])
    create index(:issues_errors, [:status, :last_occurrence_at])
    create index(:issues_errors, [:source, :last_occurrence_at])
    create index(:issues_errors, [:last_occurrence_at])

    create table(:issues_occurrences, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :error_id, references(:issues_errors, type: :binary_id, on_delete: :delete_all),
        null: false

      add :reason, :text, null: false
      add :stacktrace, :map, null: false, default: %{}
      add :context, :map, null: false, default: %{}
      add :breadcrumbs, {:array, :string}, null: false, default: []
      add :correlation_id, :string
      add :trace_id, :string, size: 32
      add :account_id, :binary_id
      add :user_id, :binary_id

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:issues_occurrences, [:error_id, :inserted_at])
    create index(:issues_occurrences, [:inserted_at])
    create index(:issues_occurrences, [:correlation_id])
  end
end
