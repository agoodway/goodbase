defmodule GoodBase.Repo.Migrations.AddTimeZoneToAccountsAndUsers do
  use Ecto.Migration

  def change do
    alter table(:accounts) do
      add :time_zone, :text, null: false, default: "Etc/UTC"
    end

    create constraint(:accounts, :accounts_time_zone_check,
             check: "char_length(time_zone) BETWEEN 1 AND 255"
           )

    alter table(:users) do
      add :time_zone, :text
    end

    create constraint(:users, :users_time_zone_check,
             check: "time_zone IS NULL OR char_length(time_zone) BETWEEN 1 AND 255"
           )
  end
end
