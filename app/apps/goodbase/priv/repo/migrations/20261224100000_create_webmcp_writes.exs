defmodule GoodBase.Repo.Migrations.CreateWebMCPWrites do
  use Ecto.Migration

  def change do
    create table(:webmcp_writes, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, :uuid, null: false
      add :user_id, :uuid, null: false
      add :tool, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:webmcp_writes, [:account_id, :inserted_at])
  end
end
