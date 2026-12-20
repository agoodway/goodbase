defmodule GoodBase.Repo.Migrations.AddMetadataToAccountsAndUsers do
  use Ecto.Migration

  def change do
    alter table(:accounts) do
      add :metadata, :map, default: %{}, null: false
    end

    alter table(:users) do
      add :metadata, :map, default: %{}, null: false
    end
  end
end
