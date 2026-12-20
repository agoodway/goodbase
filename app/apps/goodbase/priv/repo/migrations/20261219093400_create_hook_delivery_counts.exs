defmodule GoodBase.Repo.Migrations.CreateHookDeliveryCounts do
  use Ecto.Migration

  def change do
    create table(:hook_delivery_counts, primary_key: false) do
      add :binding_id, references(:plugin_bindings, type: :uuid, on_delete: :delete_all)
      add :rule_id, references(:hook_rules, type: :uuid, on_delete: :delete_all)
      add :revision, :bigint, null: false
      add :applied, :bigint, null: false
      add :duplicates, :bigint, null: false
      add :skipped, :bigint, null: false
      add :rejected, :bigint, null: false
      add :retries, :bigint, null: false
      add :failure, :text
      add :failed_at, :utc_datetime_usec
    end

    create unique_index(:hook_delivery_counts, [:binding_id])
    create unique_index(:hook_delivery_counts, [:rule_id])

    create constraint(:hook_delivery_counts, :one_target,
             check: "num_nonnulls(binding_id, rule_id) = 1"
           )
  end
end
