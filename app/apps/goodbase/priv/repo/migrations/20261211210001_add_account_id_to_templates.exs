defmodule GoodBase.Repo.Migrations.AddAccountIdToTemplates do
  use Ecto.Migration

  def change do
    alter table(:templates) do
      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all)
    end

    drop unique_index(:templates, [:key])

    create unique_index(:templates, [:key],
             where: "account_id IS NULL",
             name: :templates_global_key_index
           )

    create unique_index(:templates, [:account_id, :key],
             where: "account_id IS NOT NULL",
             name: :templates_account_key_index
           )
  end
end
