defmodule GoodBase.Repo.Migrations.ApiGrants do
  use Ecto.Migration

  def change do
    create table(:oauth_api_revisions, primary_key: false) do
      add :user_id, :uuid, primary_key: true
      add :client_id, :uuid, primary_key: true
      add :resource, :text, primary_key: true
      add :revision, :bigint, null: false, default: 1
    end

    create table(:oauth_api_grants, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :user_id, :uuid, null: false
      add :client_id, :uuid, null: false
      add :resource, :text, null: false
      add :generation, :bigint, null: false
      add :scopes, {:array, :text}, null: false
      add :revoked_at, :utc_datetime_usec
      add :reason, :text
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:oauth_api_grants, :valid_authority,
             check: "generation > 0 AND cardinality(scopes) > 0"
           )

    create index(:oauth_api_grants, [:user_id, :client_id, :resource])

    alter table(:oauth_tokens) do
      add :api_grant_id, references(:oauth_api_grants, type: :uuid)
      add :api_grant_generation, :bigint
      add :api_refresh_deadline, :bigint
    end

    create constraint(:oauth_tokens, :complete_grant,
             check:
               "(api_grant_id IS NULL) = (api_grant_generation IS NULL) AND api_grant_generation > 0"
           )

    create index(:oauth_tokens, [:api_grant_id, :api_grant_generation, :type])

    create table(:oauth_api_disconnects, primary_key: false) do
      add :grant_id, references(:oauth_api_grants, type: :uuid), primary_key: true
      add :generation, :bigint, primary_key: true
      add :attempts, :integer, null: false, default: 0
      add :due_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end

    create index(:oauth_api_disconnects, [:due_at])
  end
end
