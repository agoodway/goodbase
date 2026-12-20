defmodule GoodBase.Repo.Migrations.SpendingServicePrincipals do
  use Ecto.Migration

  def change do
    alter table(:spending_executions) do
      modify :user_id, :uuid, null: true, from: {:uuid, null: false}
      modify :membership_id, :uuid, null: true, from: {:uuid, null: false}
      add :service_account_id, :uuid
      add :service_generation, :bigint
    end

    create constraint(:spending_executions, :single_principal,
             check: """
             (user_id IS NOT NULL AND membership_id IS NOT NULL AND service_account_id IS NULL AND service_generation IS NULL)
             OR (user_id IS NULL AND membership_id IS NULL AND service_account_id IS NOT NULL AND service_generation IS NOT NULL AND service_generation > 0)
             """
           )
  end
end
