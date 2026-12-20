defmodule GoodBase.Repo.Migrations.PaidEmbeddingBatches do
  use Ecto.Migration

  def change do
    create table(:paid_embedding_batches, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, :uuid, null: false
      add :user_id, :uuid
      add :service_account_id, :uuid
      add :service_generation, :bigint
      add :operation, :text, null: false
      add :execution_id, :uuid
      add :grant_id, :uuid
      add :generation, :bigint
      add :ceiling, {:array, :text}
      add :purpose, :text, null: false
      add :constraints, :map
      add :status, :text
      add :expires_at, :utc_datetime_usec
      add :state, :text, null: false
      timestamps(type: :utc_datetime_usec, default: fragment("timezone('UTC', now())"))

      add :payer_key, :text, null: false
      add :model_id, :text, null: false
      add :model_signature, :binary, null: false
      add :manifest_digest, :binary, null: false
      add :invocation_id, :uuid
      add :lease_token, :uuid
      add :lease_until, :timestamptz
    end

    create unique_index(:paid_embedding_batches, [:payer_key, :purpose, :invocation_id],
             name: :paid_embedding_invocation
           )

    create index(:paid_embedding_batches, [:state, :lease_until])

    create table(:paid_embedding_items, primary_key: false) do
      add :batch_id, references(:paid_embedding_batches, type: :uuid), primary_key: true
      add :ordinal, :integer, primary_key: true
      add :model_id, :text, null: false
      add :chunk_id, :bigint, null: false
      add :version_id, :bigint, null: false
      add :input_digest, :binary, null: false
      add :active, :boolean, null: false, default: true
    end

    create unique_index(:paid_embedding_items, [:model_id, :chunk_id], where: "active")

    create table(:paid_embedding_cooldowns, primary_key: false) do
      add :model_id, :text, primary_key: true
      add :payer_key, :text, primary_key: true
      add :retry_after, :timestamptz, null: false
    end

    create index(:paid_embedding_cooldowns, [:retry_after])
  end
end
