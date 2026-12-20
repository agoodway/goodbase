defmodule GoodBase.Repo.Migrations.CreatePluginClusterLeases do
  use Ecto.Migration

  def change do
    create table(:plugin_cluster_leases, primary_key: false) do
      add :plugin_id, :text, primary_key: true
      add :runtime_key, :text, primary_key: true
      add :contract_id, :text, null: false
      add :owner, :uuid, null: false
      add :fence, :bigint, null: false
      add :expires_at, :timestamptz, null: false
    end

    create constraint(:plugin_cluster_leases, :positive_fence, check: "fence > 0")
  end
end
