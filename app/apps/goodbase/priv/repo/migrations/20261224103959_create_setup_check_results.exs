defmodule GoodBase.Repo.Migrations.CreateSetupCheckResults do
  use Ecto.Migration

  def change do
    create table(:setup_check_results, primary_key: false) do
      add :provider, :text, null: false
      add :step_id, :text, null: false
      add :label, :text, null: false
      add :position, :integer, null: false
      add :status, :text, null: false
      add :detail, :text
      add :required, :boolean, null: false
      add :checked_at, :utc_datetime_usec, null: false
    end

    create unique_index(:setup_check_results, [:provider, :step_id])
  end
end
