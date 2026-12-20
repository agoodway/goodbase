defmodule GoodBase.Repo.Migrations.ValidateInboundPluginOwnership do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true
  @tables [:inbound_webhook_endpoints, :inbound_webhook_events]

  def up do
    for table_name <- @tables do
      execute("ALTER TABLE #{table_name} VALIDATE CONSTRAINT #{table_name}_plugin_owner")
      create_if_not_exists plugin_index(table_name)
    end
  end

  def down do
    for table_name <- @tables do
      drop_if_exists plugin_index(table_name)
    end
  end

  defp plugin_index(table_name) do
    index(table_name, [:account_id, :plugin_id],
      where: "plugin_id IS NOT NULL",
      concurrently: true
    )
  end
end
