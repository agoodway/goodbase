defmodule GoodBase.Repo.Migrations.CreateInboundWebhooks do
  use Ecto.Migration

  def change do
    create table(:inbound_webhook_endpoints, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: true

      add :name, :text, null: false
      add :description, :text
      add :token, :text, null: false
      add :handler, :text, null: false
      add :auth_type, :text, null: false
      add :auth_config, :map, null: false, default: %{}
      # Cloak ciphertext.
      add :secret, :binary, null: false
      add :previous_secret, :binary
      add :previous_secret_expires_at, :utc_datetime_usec
      add :enabled, :boolean, null: false, default: true
      add :last_received_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:inbound_webhook_endpoints, [:token])
    create index(:inbound_webhook_endpoints, [:account_id])

    create constraint(:inbound_webhook_endpoints, :inbound_webhook_endpoints_auth_type_check,
             check:
               "auth_type IN ('standard_webhooks', 'hmac_sha256', 'bearer', 'header_secret', 'custom')"
           )

    create table(:inbound_webhook_events, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :endpoint_id,
          references(:inbound_webhook_endpoints, type: :binary_id, on_delete: :delete_all),
          null: false

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: true

      add :handler, :text, null: false
      add :external_id, :text
      add :event_type, :text
      add :status, :text, null: false, default: "pending"
      add :raw_body, :text, null: false
      add :headers, :map, null: false, default: %{}
      add :attempt_count, :integer, null: false, default: 0
      add :next_attempt_at, :utc_datetime_usec
      add :lease_until, :utc_datetime_usec
      add :processed_at, :utc_datetime_usec
      add :last_error, :text
      add :received_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:inbound_webhook_events, [:endpoint_id, :external_id],
             where: "external_id IS NOT NULL",
             name: :inbound_webhook_events_endpoint_external_id_index
           )

    create index(:inbound_webhook_events, [:endpoint_id, desc: :received_at])
    create index(:inbound_webhook_events, [:account_id, desc: :received_at])
    create index(:inbound_webhook_events, [:received_at])

    create index(:inbound_webhook_events, [:next_attempt_at],
             where: "status = 'pending'",
             name: :inbound_webhook_events_pending_index
           )

    create constraint(:inbound_webhook_events, :inbound_webhook_events_status_check,
             check: "status IN ('pending', 'processed', 'ignored', 'failed')"
           )

    create table(:inbound_webhook_attempts, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :event_id,
          references(:inbound_webhook_events, type: :binary_id, on_delete: :delete_all),
          null: false

      add :attempted_at, :utc_datetime_usec, null: false
      add :manual, :boolean, null: false, default: false
      add :outcome, :text, null: false
      add :duration_ms, :integer, null: false
      add :error, :text
    end

    create index(:inbound_webhook_attempts, [:event_id, :attempted_at])

    create constraint(:inbound_webhook_attempts, :inbound_webhook_attempts_outcome_check,
             check: "outcome IN ('processed', 'ignored', 'failed')"
           )
  end
end
