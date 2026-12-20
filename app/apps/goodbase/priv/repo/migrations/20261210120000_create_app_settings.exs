defmodule GoodBase.Repo.Migrations.CreateAppSettings do
  use Ecto.Migration

  def change do
    # A superadmin's override of one setting. A setting without a row uses its
    # configured value or its default.
    create table(:app_settings, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :key, :string, null: false
      add :value, :map, null: false
      add :updated_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)

      timestamps(type: :utc_datetime)
    end

    create unique_index(:app_settings, [:key])
  end
end
