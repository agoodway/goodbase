defmodule GoodBase.Repo.Migrations.SupportPaidTurns do
  use Ecto.Migration

  def change do
    create table(:support_paid_turns, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, :uuid, null: false
      add :user_id, :uuid
      add :service_account_id, :uuid
      add :service_generation, :bigint
      add :operation, :text, null: false
      add :execution_id, :uuid
      add :grant_id, :uuid
      add :generation, :bigint
      add :ceiling, {:array, :text}
      add :purpose, :text, null: false
      add :constraints, :map
      add :status, :text
      add :expires_at, :utc_datetime_usec
      add :state, :text, null: false
      timestamps(type: :utc_datetime_usec, default: fragment("timezone('UTC', now())"))

      add :trigger_id, :uuid, null: false
      add :session_id, :uuid, null: false
      add :round, :integer, null: false, default: 0
      add :progress, :map, null: false, default: %{}
    end

    create unique_index(:support_paid_turns, [:trigger_id])
    create index(:support_paid_turns, [:session_id, :state])
  end
end
