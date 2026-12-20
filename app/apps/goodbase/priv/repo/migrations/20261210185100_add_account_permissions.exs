defmodule GoodBase.Repo.Migrations.AddAccountPermissions do
  use Ecto.Migration

  def change do
    alter table(:accounts) do
      add :permission_mode, :string, null: false, default: "all"
    end

    create table(:account_permissions, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :permission, :string, null: false

      timestamps(type: :utc_datetime)
    end

    create unique_index(:account_permissions, [:account_id, :permission])
  end
end
