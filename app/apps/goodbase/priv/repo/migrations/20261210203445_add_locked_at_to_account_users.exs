defmodule GoodBase.Repo.Migrations.AddLockedAtToAccountUsers do
  use Ecto.Migration

  def change do
    alter table(:account_users) do
      add :locked_at, :utc_datetime_usec
    end
  end
end
