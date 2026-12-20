defmodule GoodBase.Repo.Migrations.CreateDebugLogEntries do
  use Ecto.Migration

  def change do
    create table(:debug_log_entries, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :event, :string, null: false
      add :level, :string, null: false, default: "info"
      # No foreign key: an entry can name an account that is not committed
      # yet or was just deleted, and it must still be stored.
      add :account_id, :binary_id
      add :correlation_id, :string
      add :occurred_at, :utc_datetime_usec, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :data, :map, null: false, default: %{}
    end

    create index(:debug_log_entries, [:occurred_at, :id])
    create index(:debug_log_entries, [:event, :occurred_at])
    create index(:debug_log_entries, [:account_id, :occurred_at])
    create index(:debug_log_entries, [:correlation_id])
  end
end
