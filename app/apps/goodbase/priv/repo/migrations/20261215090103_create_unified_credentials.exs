defmodule GoodBase.Repo.Migrations.CreateUnifiedCredentials do
  use Ecto.Migration

  def change do
    create table(:service_account_credentials, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, :uuid, null: false

      add :service_account_id,
          references(:service_accounts,
            type: :uuid,
            with: [account_id: :account_id],
            on_delete: :delete_all
          ),
          null: false

      add :kind, :string, null: false
      add :oauth_client_id, references(:oauth_clients, type: :uuid, on_delete: :delete_all)
      add :name, :string, null: false
      add :scopes, {:array, :string}, null: false
      add :secret_prefix, :string, null: false
      add :secret_hash, :string, null: false
      add :status, :string, null: false, default: "active"
      add :expires_at, :utc_datetime_usec
      add :last_used_at, :utc_datetime_usec
      add :created_by_user_id, :uuid, null: false
      add :revoked_by_user_id, :uuid
      add :revoked_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:service_account_credentials, [:secret_hash])

    create unique_index(:service_account_credentials, [:oauth_client_id],
             where: "oauth_client_id IS NOT NULL"
           )

    create index(:service_account_credentials, [:account_id, :service_account_id])
    create index(:service_account_credentials, [:account_id, :service_account_id, :kind])

    for {name, check} <- [
          kind_check: "kind IN ('api_key', 'oauth_client')",
          status_check: "status IN ('active', 'revoked')",
          scopes_non_empty: "cardinality(scopes) > 0",
          revoked_at_consistency: "(status = 'revoked') = (revoked_at IS NOT NULL)",
          oauth_client_consistency: "(kind = 'oauth_client') = (oauth_client_id IS NOT NULL)",
          api_key_expiry: "kind <> 'api_key' OR expires_at IS NOT NULL"
        ] do
      create constraint(
               :service_account_credentials,
               "service_account_credentials_#{name}",
               check: check
             )
    end

    create table(:admin_api_keys, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :admin_user_id, references(:users, type: :uuid, on_delete: :delete_all), null: false
      add :name, :string, null: false
      add :scopes, {:array, :string}, null: false
      add :cross_account, :boolean, null: false, default: false
      add :token_prefix, :string, null: false
      add :token_hash, :string, null: false
      add :status, :string, null: false, default: "active"
      add :expires_at, :utc_datetime_usec, null: false
      add :last_used_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create index(:admin_api_keys, [:admin_user_id])
    create unique_index(:admin_api_keys, [:token_hash])

    for {name, check} <- [
          status_check: "status IN ('active', 'revoked')",
          scopes_non_empty: "cardinality(scopes) > 0",
          revoked_at_consistency: "(status = 'revoked') = (revoked_at IS NOT NULL)"
        ] do
      create constraint(:admin_api_keys, "admin_api_keys_#{name}", check: check)
    end

    alter table(:stored_files) do
      # Only the uploader column is cleared: account_id must survive the delete.
      add :uploaded_by_service_account_id,
          references(:service_accounts,
            type: :uuid,
            with: [account_id: :account_id],
            on_delete: {:nilify, [:uploaded_by_service_account_id]}
          )
    end

    create index(:stored_files, [:account_id, :uploaded_by_service_account_id])

    create constraint(:stored_files, :stored_files_single_uploader,
             check:
               "NOT (uploaded_by_id IS NOT NULL AND uploaded_by_service_account_id IS NOT NULL)"
           )
  end
end
