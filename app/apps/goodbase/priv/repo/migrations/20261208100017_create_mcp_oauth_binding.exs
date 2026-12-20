defmodule GoodBase.Repo.Migrations.CreateMcpOauthBinding do
  use Ecto.Migration

  def up do
    alter table(:oauth_tokens) do
      add :resource, :text
    end

    create index(:oauth_tokens, [:resource])

    create table(:oauth_consents, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :client_id, :string, null: false
      add :resource, :text, null: false
      add :scopes, {:array, :string}, null: false, default: []
      add :identity_basis, :string, null: false, default: "preregistered"

      timestamps(type: :utc_datetime)
    end

    create unique_index(:oauth_consents, [:user_id, :client_id, :resource])

    create table(:oauth_rate_limits, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :bucket, :text, null: false
      add :window_started_at, :utc_datetime, null: false
      add :count, :integer, null: false, default: 0

      timestamps(type: :utc_datetime)
    end

    create unique_index(:oauth_rate_limits, [:bucket, :window_started_at])
    create index(:oauth_rate_limits, [:window_started_at])

    execute("""
    CREATE UNIQUE INDEX oauth_clients_metadata_client_id_index
    ON oauth_clients ((metadata->>'client_id'))
    WHERE coalesce(metadata->>'client_id', '') <> ''
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS oauth_clients_metadata_client_id_index")
    drop table(:oauth_rate_limits)
    drop table(:oauth_consents)
    drop index(:oauth_tokens, [:resource])

    alter table(:oauth_tokens) do
      remove :resource
    end
  end
end
