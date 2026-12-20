defmodule GoodBase.Repo.Migrations.AddEnabledToFeatureFlagAccounts do
  use Ecto.Migration

  def change do
    alter table(:feature_flag_accounts) do
      add :enabled, :boolean, null: false, default: true
      add :updated_at, :utc_datetime, null: false, default: fragment("now()")
    end
  end
end
