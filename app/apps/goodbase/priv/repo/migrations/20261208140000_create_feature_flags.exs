defmodule GoodBase.Repo.Migrations.CreateFeatureFlags do
  use Ecto.Migration

  def change do
    create table(:feature_flags, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :description, :text
      add :enabled, :boolean, null: false, default: false

      timestamps(type: :utc_datetime)
    end

    create unique_index(:feature_flags, [:name])

    # Accounts a flag is on for while it is off for everyone else.
    create table(:feature_flag_accounts, primary_key: false) do
      add :feature_flag_id,
          references(:feature_flags, type: :binary_id, on_delete: :delete_all),
          primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create index(:feature_flag_accounts, [:account_id])
  end
end
