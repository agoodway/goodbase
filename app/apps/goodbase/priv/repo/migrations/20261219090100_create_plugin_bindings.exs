defmodule GoodBase.Repo.Migrations.CreatePluginBindings do
  use Ecto.Migration

  def change do
    create table(:plugin_bindings, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid, on_delete: :delete_all), null: false
      add :plugin_id, :text, null: false
      add :enabled, :boolean, null: false
      add :generation, :uuid, null: false
      add :revision, :bigint, null: false
      add :contract_id, :text, null: false
      add :settings_version, :integer, null: false
      add :capabilities, {:array, :text}, null: false
      add :settings, :map, null: false
      add :secret_refs, :map, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:plugin_bindings, [:account_id, :plugin_id])

    create index(:plugin_bindings, [:account_id, :plugin_id],
             where: "enabled",
             name: :enabled_plugin_bindings
           )

    create constraint(:plugin_bindings, :valid_binding,
             check: """
             revision > 0 AND settings_version > 0 AND btrim(plugin_id) <> '' AND btrim(contract_id) <> ''
             AND jsonb_typeof(settings) = 'object' AND jsonb_typeof(secret_refs) = 'object'
             """
           )

    create table(:plugin_worker_leases, primary_key: false) do
      add :binding_id, references(:plugin_bindings, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :worker_key, :text, primary_key: true
      add :generation, :uuid, null: false
      add :owner, :uuid, null: false
      add :fence, :bigint, null: false
      add :expires_at, :utc_datetime_usec, null: false
    end

    create constraint(:plugin_worker_leases, :positive_fence, check: "fence > 0")
  end
end
