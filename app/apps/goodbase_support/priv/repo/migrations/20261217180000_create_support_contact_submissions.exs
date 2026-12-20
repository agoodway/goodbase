defmodule GoodBase.Repo.Migrations.CreateSupportContactSubmissions do
  use Ecto.Migration

  def change do
    create table(:support_contact_submissions, primary_key: false) do
      add :key, :uuid, primary_key: true
      add :digest, :binary, null: false
    end
  end
end
