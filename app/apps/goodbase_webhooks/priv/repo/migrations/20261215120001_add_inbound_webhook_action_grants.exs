defmodule GoodBase.Repo.Migrations.AddInboundWebhookActionGrants do
  use Ecto.Migration

  def up do
    create table(:inbound_webhook_grants, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :endpoint_id,
          references(:inbound_webhook_endpoints,
            type: :binary_id,
            with: [account_id: :account_id],
            on_delete: :delete_all
          ),
          null: false

      add :service_account_id,
          references(:service_accounts,
            type: :binary_id,
            with: [account_id: :account_id],
            on_delete: :nothing
          ),
          null: false

      add :service_account_generation, :bigint, null: false
      add :handler, :text, null: false
      add :permissions, {:array, :text}, null: false
      add :created_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :revoked_at, :utc_datetime_usec
      add :revoked_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :revoke_reason, :text

      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:inbound_webhook_grants, [:endpoint_id, :inserted_at])
    create index(:inbound_webhook_grants, [:account_id, :service_account_id])
    create unique_index(:inbound_webhook_grants, [:id, :endpoint_id])

    create constraint(:inbound_webhook_grants, :inbound_webhook_grants_valid_check,
             check:
               "service_account_generation > 0 AND cardinality(permissions) > 0 " <>
                 "AND btrim(handler) <> '' AND (revoked_at IS NULL) = (revoke_reason IS NULL)"
           )

    alter table(:inbound_webhook_endpoints) do
      add :current_grant_id, :binary_id
    end

    alter table(:inbound_webhook_events) do
      add :grant_id, :binary_id
    end

    execute """
    ALTER TABLE inbound_webhook_endpoints
      ADD CONSTRAINT inbound_webhook_endpoints_current_grant_id_fkey
      FOREIGN KEY (current_grant_id, id)
      REFERENCES inbound_webhook_grants (id, endpoint_id)
      ON DELETE NO ACTION
      NOT VALID
    """

    execute """
    ALTER TABLE inbound_webhook_events
      ADD CONSTRAINT inbound_webhook_events_grant_id_fkey
      FOREIGN KEY (grant_id, endpoint_id)
      REFERENCES inbound_webhook_grants (id, endpoint_id)
      ON DELETE NO ACTION
      NOT VALID
    """
  end

  def down do
    execute "ALTER TABLE inbound_webhook_events DROP CONSTRAINT IF EXISTS inbound_webhook_events_grant_id_fkey"

    execute "ALTER TABLE inbound_webhook_endpoints DROP CONSTRAINT IF EXISTS inbound_webhook_endpoints_current_grant_id_fkey"

    alter table(:inbound_webhook_events) do
      remove :grant_id
    end

    alter table(:inbound_webhook_endpoints) do
      remove :current_grant_id
    end

    drop table(:inbound_webhook_grants)
  end
end
