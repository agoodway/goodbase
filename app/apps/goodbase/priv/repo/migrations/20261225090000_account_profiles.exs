defmodule GoodBase.Repo.Migrations.AccountProfiles do
  use Ecto.Migration

  def change do
    create table(:account_profile_config, primary_key: false) do
      add :id, :integer, primary_key: true
      add :generation, :bigint, null: false, default: 0
      add :snapshot, :map, null: false, default: %{}
    end

    execute "INSERT INTO account_profile_config(id) VALUES (1)",
            "DELETE FROM account_profile_config"

    create table(:account_profiles, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :key, :text, null: false
      add :label, :text, null: false
      add :ownership, :text, null: false
      add :state, :text, null: false, default: "active"
      add :values, :map, null: false, default: %{}
      add :generation, :bigint, null: false, default: 0
      add :revision, :bigint, null: false, default: 1
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:account_profiles, [:key])

    create table(:account_profile_assignments, primary_key: false) do
      add :account_id, references(:accounts, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :profile_id, references(:account_profiles, type: :uuid, on_delete: :restrict),
        null: false

      add :revision, :bigint, null: false, default: 1
      timestamps(type: :utc_datetime_usec)
    end

    create index(:account_profile_assignments, [:profile_id])

    create table(:account_profile_overrides, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid, on_delete: :delete_all)
      add :profile_id, references(:account_profiles, type: :uuid, on_delete: :delete_all)
      add :key, :text, null: false
      add :value, :map, null: false
      add :reason, :text
      add :actor_id, :uuid
      add :internal, :boolean, null: false, default: false
      add :expires_at, :utc_datetime_usec
      add :revision, :bigint, null: false, default: 1
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:account_profile_overrides, :valid_target,
             check:
               "(account_id IS NULL OR profile_id IS NULL) AND (expires_at IS NULL OR account_id IS NOT NULL)"
           )

    create unique_index(:account_profile_overrides, [:account_id, :key],
             where: "expires_at IS NULL",
             name: :account_permanent
           )

    create unique_index(:account_profile_overrides, [:account_id, :key],
             where: "expires_at IS NOT NULL",
             name: :account_temporary
           )

    create unique_index(:account_profile_overrides, [:profile_id, :key])

    create unique_index(:account_profile_overrides, [:key],
             where: "account_id IS NULL AND profile_id IS NULL"
           )

    create index(:account_profile_overrides, [:expires_at])

    create table(:account_profile_reviews, primary_key: false) do
      add :key, :text, primary_key: true
      add :fingerprint, :text, null: false
      add :actor_id, :uuid
    end

    create table(:usage_windows, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid, on_delete: :delete_all), null: false
      add :key, :text, null: false
      add :period, :utc_datetime_usec, null: false
      add :current, :bigint, null: false, default: 0
      add :reserved, :bigint, null: false, default: 0
    end

    create index(:usage_windows, [:key, :period])
    create unique_index(:usage_windows, [:account_id, :key, :period])

    create table(:usage_receipts, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid, on_delete: :delete_all), null: false
      add :key, :text, null: false
      add :window_id, references(:usage_windows, type: :uuid, on_delete: :delete_all), null: false
      add :event_id, :text, null: false
      add :units, :bigint, null: false
      add :actual_units, :bigint
      add :kind, :text, null: false
      add :state, :text, null: false
      add :expires_at, :utc_datetime_usec
    end

    create unique_index(:usage_receipts, [:account_id, :key, :event_id])
    create index(:usage_receipts, [:expires_at], where: "state = 'pending'")

    create table(:account_profile_events, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid, on_delete: :delete_all)
      add :kind, :text, null: false
      add :payload, :map, null: false
      add :inserted_at, :utc_datetime_usec, null: false, default: fragment("now()")
      add :processed_at, :utc_datetime_usec
    end

    create index(:account_profile_events, [:inserted_at, :id], where: "processed_at IS NULL")

    create index(:account_profile_events, [:inserted_at, :id],
             name: :account_profile_history,
             where: "kind = 'change'"
           )

    create index(:usage_receipts, [:window_id, :state, :expires_at])

    create table(:account_profile_deliveries, primary_key: false) do
      add :identity, :text, primary_key: true
      add :inserted_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end
  end
end
