defmodule GoodBase.Repo.Migrations.CreateWebhooks do
  use Ecto.Migration

  def change do
    create table(:webhook_endpoints, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :url, :text, null: false
      add :description, :text
      add :event_types, {:array, :text}, null: false
      # Vault ciphertext.
      add :secret, :binary, null: false
      add :previous_secret, :binary
      add :previous_secret_expires_at, :utc_datetime_usec
      add :enabled, :boolean, null: false, default: true
      add :disabled_reason, :text
      add :disabled_at, :utc_datetime_usec
      add :failing_since, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create index(:webhook_endpoints, [:account_id])

    create constraint(:webhook_endpoints, :webhook_endpoints_event_types_not_empty,
             check: "cardinality(event_types) > 0"
           )

    create constraint(:webhook_endpoints, :webhook_endpoints_disabled_reason_check,
             check:
               "(enabled AND disabled_reason IS NULL) OR " <>
                 "(NOT enabled AND disabled_reason IN ('gone', 'failing', 'manual'))"
           )

    create table(:webhook_events, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :type, :text, null: false
      # The exact bytes every attempt sends and signs.
      add :body, :text, null: false
      add :test, :boolean, null: false, default: false
      add :occurred_at, :utc_datetime_usec, null: false
      add :inserted_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end

    create index(:webhook_events, [:inserted_at])

    create table(:webhook_deliveries, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :event_id, references(:webhook_events, type: :binary_id, on_delete: :delete_all),
        null: false

      add :endpoint_id,
          references(:webhook_endpoints, type: :binary_id, on_delete: :delete_all),
          null: false

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :status, :text, null: false, default: "pending"
      add :attempt_count, :integer, null: false, default: 0
      add :next_attempt_at, :utc_datetime_usec
      add :lease_until, :utc_datetime_usec
      add :delivered_at, :utc_datetime_usec
      add :last_status_code, :integer

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:webhook_deliveries, [:event_id, :endpoint_id])
    create index(:webhook_deliveries, [:endpoint_id, desc: :inserted_at])
    create index(:webhook_deliveries, [:account_id, desc: :inserted_at])

    create index(:webhook_deliveries, [:next_attempt_at],
             where: "status = 'pending'",
             name: :webhook_deliveries_pending_index
           )

    create constraint(:webhook_deliveries, :webhook_deliveries_status_check,
             check: "status IN ('pending', 'succeeded', 'failed')"
           )

    create table(:webhook_attempts, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :delivery_id,
          references(:webhook_deliveries, type: :binary_id, on_delete: :delete_all),
          null: false

      add :attempted_at, :utc_datetime_usec, null: false
      add :manual, :boolean, null: false, default: false
      add :status_code, :integer
      add :duration_ms, :integer, null: false
      add :error, :text
      add :response_body, :text
    end

    create index(:webhook_attempts, [:delivery_id, :attempted_at])
  end
end
