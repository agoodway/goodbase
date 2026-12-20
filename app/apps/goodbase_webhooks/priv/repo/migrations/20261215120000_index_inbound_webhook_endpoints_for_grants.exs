defmodule GoodBase.Repo.Migrations.IndexInboundWebhookEndpointsForGrants do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    # Target for the composite same-owner foreign key from inbound_webhook_grants.
    create_if_not_exists unique_index(:inbound_webhook_endpoints, [:id, :account_id],
      concurrently: true
    )
  end

  def down do
    drop_if_exists unique_index(:inbound_webhook_endpoints, [:id, :account_id],
      concurrently: true
    )
  end
end
