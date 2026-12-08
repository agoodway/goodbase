defmodule GoodBase.Repo.Migrations.CreateRoles do
  use Ecto.Migration

  def change do
    create table(:roles, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :name, :string, null: false
      add :description, :text
      add :template_key, :string
      add :lock_version, :integer, null: false, default: 1

      timestamps(type: :utc_datetime)
    end

    create unique_index(:roles, ["account_id", "lower(name)"],
             name: :roles_account_id_lower_name_index
           )

    create unique_index(:roles, [:account_id, :template_key],
             where: "template_key IS NOT NULL",
             name: :roles_account_id_template_key_index
           )

    create unique_index(:roles, [:id, :account_id])

    create table(:role_permissions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :role_id, references(:roles, type: :binary_id, on_delete: :delete_all), null: false
      add :permission, :string, null: false

      timestamps(type: :utc_datetime)
    end

    create unique_index(:role_permissions, [:role_id, :permission])
    create index(:role_permissions, [:permission])

    create unique_index(:account_users, [:id, :account_id])

    create table(:account_user_roles, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :account_id, :binary_id, null: false

      # Composite keys prevent assigning a role from another account.
      add :account_user_id,
          references(:account_users,
            type: :binary_id,
            with: [account_id: :account_id],
            on_delete: :delete_all
          ),
          null: false

      add :role_id,
          references(:roles,
            type: :binary_id,
            with: [account_id: :account_id],
            on_delete: :delete_all
          ),
          null: false

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create unique_index(:account_user_roles, [:account_user_id, :role_id])
    create index(:account_user_roles, [:role_id])
  end
end
