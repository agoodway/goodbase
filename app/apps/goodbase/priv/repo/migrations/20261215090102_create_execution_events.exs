defmodule GoodBase.Repo.Migrations.CreateExecutionEvents do
  use Ecto.Migration

  def change do
    create table(:execution_events, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid, on_delete: :delete_all), null: false

      add :service_account_id,
          references(:service_accounts,
            type: :uuid,
            with: [account_id: :account_id],
            on_delete: :delete_all
          )

      add :membership_id, :uuid
      add :user_id, :uuid
      add :details, :map, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create constraint(:execution_events, :exactly_one_principal,
             check:
               "(service_account_id IS NULL AND membership_id IS NOT NULL AND user_id IS NOT NULL) OR (service_account_id IS NOT NULL AND membership_id IS NULL AND user_id IS NULL)"
           )

    create index(:execution_events, [:account_id, :inserted_at])
  end
end
