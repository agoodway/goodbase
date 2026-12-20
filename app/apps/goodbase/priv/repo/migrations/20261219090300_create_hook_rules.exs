defmodule GoodBase.Repo.Migrations.CreateHookRules do
  use Ecto.Migration

  def change do
    create table(:hook_rules, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :hook_key, :string, null: false
      add :hook_version, :bigint, null: false
      add :kind, :string, null: false
      add :priority, :integer, null: false
      add :definition, :map, null: false
      add :bindings, :map, null: false, default: %{}
      add :enabled, :boolean, null: false, default: false
      add :revision, :bigint, null: false, default: 1
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:hook_rules, :valid_rule,
             check: """
             revision > 0 AND hook_version > 0 AND priority BETWEEN 0 AND 999 AND
             kind IN ('deny','filter','contribute','override','action') AND
             jsonb_typeof(definition) = 'object' AND jsonb_typeof(bindings) = 'object'
             """
           )

    create index(:hook_rules, [:account_id, :hook_key, :enabled, :priority, :id])

    create unique_index(:hook_rules, [:account_id, :hook_key],
             where: "enabled AND kind = 'override'"
           )
  end
end
