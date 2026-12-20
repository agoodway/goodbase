defmodule GoodBase.Repo.Migrations.InboundPluginOwnership do
  use Ecto.Migration

  def change do
    for table_name <- [:inbound_webhook_endpoints, :inbound_webhook_events] do
      event? = table_name == :inbound_webhook_events

      alter table(table_name) do
        add :plugin_activation, :text
        add :plugin_id, :text
        add :plugin_capability, :text
        add :plugin_contract_id, :text
        if event?, do: add(:plugin_generation, :uuid)
      end

      columns = "plugin_activation, plugin_id, plugin_capability, plugin_contract_id"
      fields = if event?, do: columns <> ", plugin_generation", else: columns

      create constraint(table_name, :"#{table_name}_plugin_owner",
               validate: false,
               check: """
               num_nonnulls(#{fields}) = 0 OR (
                 num_nulls(#{fields}) = 0 AND
                 (plugin_activation = 'installation' OR
                  (plugin_activation IN ('managed', 'account') AND account_id IS NOT NULL))
               )
               """
             )
    end
  end
end
