defmodule GoodBase.Repo.Migrations.PluginInstallations do
  use Ecto.Migration

  def change do
    create table(:plugin_installations, primary_key: false) do
      add :plugin_id, :text, primary_key: true
      add :mode, :text, null: false
      add :generation, :uuid, null: false
      add :revision, :bigint, null: false
      add :enabled, :boolean, null: false
      add :status, :text, null: false
      add :contract_id, :text, null: false
      add :settings_version, :integer, null: false
      add :capabilities, {:array, :text}, null: false
      add :settings, :map, null: false
      add :secret_refs, :map, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:plugin_installations, :valid_installation,
             check:
               "revision > 0 AND mode IN ('account','managed','installation') AND (NOT enabled OR mode = 'installation')"
           )

    alter table(:plugin_bindings) do
      add :mode, :text, null: false, default: "account"
      add :source_generation, :uuid
    end

    create constraint(:plugin_bindings, :binding_source,
             check:
               "(mode IN ('account','managed') AND source_generation IS NULL) OR (mode = 'installation' AND source_generation IS NOT NULL)"
           )

    create index(:plugin_bindings, [:plugin_id, :mode, :enabled])
  end
end
