defmodule GoodBase.Repo.Migrations.SpendingCategories do
  use Ecto.Migration

  def change do
    alter table(:spending_executions) do
      add :category, :text
    end

    alter table(:spending_calls) do
      add :category, :text
      add :profile_id, :uuid
    end

    create table(:spending_alert_deliveries, primary_key: false) do
      add :identity, :text, primary_key: true
      add :inserted_at, :timestamptz, null: false, default: fragment("now()")
    end
  end
end
