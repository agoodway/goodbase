defmodule GoodBase.Repo.Migrations.ValidateInboundWebhookActionGrants do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    execute """
    ALTER TABLE inbound_webhook_endpoints
      VALIDATE CONSTRAINT inbound_webhook_endpoints_current_grant_id_fkey
    """

    execute """
    ALTER TABLE inbound_webhook_events
      VALIDATE CONSTRAINT inbound_webhook_events_grant_id_fkey
    """

    create_if_not_exists index(:inbound_webhook_events, [:grant_id],
      where: "grant_id IS NOT NULL",
      concurrently: true
    )
  end

  def down do
    drop_if_exists index(:inbound_webhook_events, [:grant_id],
      where: "grant_id IS NOT NULL",
      concurrently: true
    )
  end
end
