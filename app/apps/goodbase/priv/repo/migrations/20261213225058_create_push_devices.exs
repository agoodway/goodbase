defmodule GoodBase.Repo.Migrations.CreatePushDevices do
  use Ecto.Migration

  def change do
    create table(:push_devices, primary_key: false) do
      add :installation_id, :binary_id, primary_key: true
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :topic, :text, null: false
      add :environment, :text, null: false
      add :token, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false, default: fragment("now()")
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:push_devices, [:user_id])
    create unique_index(:push_devices, [:topic, :environment, :token])

    create table(:notification_push_deliveries, primary_key: false) do
      add :notification_id, references(:notifications, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :installation_id, :binary_id, primary_key: true
      add :lease_until, :utc_datetime_usec
    end
  end
end
