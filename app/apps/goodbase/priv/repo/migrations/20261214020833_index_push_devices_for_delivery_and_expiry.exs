defmodule GoodBase.Repo.Migrations.IndexPushDevicesForDeliveryAndExpiry do
  use Ecto.Migration

  def change do
    create index(:push_devices, [:updated_at, :installation_id])
    create index(:push_devices, [:user_id, :topic, :environment, :installation_id])
    drop index(:push_devices, [:user_id])
  end
end
