defmodule GoodBase.Repo.Migrations.CreateAccountFlowRuns do
  use Ecto.Migration

  def change do
    # Which account and user started a pgflow run. pgflow owns its own tables
    # and prunes them, so run_id is not a foreign key.
    create table(:account_flow_runs, primary_key: false) do
      add :run_id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :user_id, references(:users, type: :binary_id, on_delete: :nilify_all)

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create index(:account_flow_runs, [:account_id])
  end
end
