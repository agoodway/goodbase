defmodule GoodBase.Repo.Migrations.CreateVaultKeyChecks do
  use Ecto.Migration

  def change do
    create table(:vault_key_checks, primary_key: false) do
      add :namespace, :text, primary_key: true
      add :key_id, :text, primary_key: true
      add :check, :bytea, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end
  end
end
