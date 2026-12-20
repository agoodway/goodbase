defmodule GoodBase.Repo.Migrations.CreateServiceAccounts do
  use Ecto.Migration

  def change do
    create table(:service_accounts, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid, on_delete: :delete_all), null: false
      add :creator_id, :uuid, null: false
      add :name, :string, null: false
      add :purpose, :text, null: false
      add :status, :string, null: false
      add :generation, :bigint, null: false
      add :lock_version, :bigint, null: false
      add :daily_usd_cents, :bigint
      add :reason, :string, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:service_accounts, [:account_id, :id])

    create unique_index(:service_accounts, [:account_id, "lower(btrim(name))"],
             where: "status <> 'revoked'",
             name: :live_service_name
           )

    create constraint(:service_accounts, :valid_service,
             check:
               "status IN ('active','suspended','revoked') AND generation > 0 AND lock_version > 0 AND daily_usd_cents >= 0 AND btrim(name) <> '' AND btrim(purpose) <> ''"
           )

    create table(:service_account_permissions, primary_key: false) do
      add :account_id, :uuid, primary_key: true

      add :service_account_id,
          references(:service_accounts,
            type: :uuid,
            with: [account_id: :account_id],
            on_delete: :delete_all
          ),
          primary_key: true

      add :name, :string, primary_key: true
    end

    create table(:service_account_events, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, :uuid, null: false

      add :service_account_id,
          references(:service_accounts,
            type: :uuid,
            with: [account_id: :account_id],
            on_delete: :delete_all
          ),
          null: false

      add :actor_id, :uuid, null: false
      add :action, :string, null: false
      add :details, :map, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:service_account_events, [:account_id, :service_account_id, :inserted_at])

    execute """
            CREATE FUNCTION invalidate_service_accounts() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
              UPDATE service_accounts SET generation = generation + 1, lock_version = lock_version + 1,
                reason = 'Account suspended', updated_at = timezone('utc', now())
              WHERE account_id = NEW.id AND status <> 'revoked';
              RETURN NEW;
            END $$
            """,
            "DROP FUNCTION invalidate_service_accounts()"

    execute """
            CREATE TRIGGER invalidate_service_accounts AFTER UPDATE OF status ON accounts
            FOR EACH ROW WHEN (OLD.status = 'active' AND NEW.status <> 'active')
            EXECUTE FUNCTION invalidate_service_accounts()
            """,
            "DROP TRIGGER invalidate_service_accounts ON accounts"
  end
end
