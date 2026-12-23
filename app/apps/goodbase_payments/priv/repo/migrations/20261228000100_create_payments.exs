defmodule GoodBase.Repo.Migrations.CreatePayments do
  use Ecto.Migration

  def change do
    create table(:payments_customers, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :provider, :text, null: false, default: "stripe"
      add :provider_customer_id, :text, null: false
      add :livemode, :boolean, null: false, default: false
      add :email, :text
      add :name, :text
      add :currency, :text
      add :deleted_at, :utc_datetime_usec
      add :open_checkout_session_id, :text
      add :open_checkout_url, :text
      add :open_checkout_fingerprint, :text
      add :open_checkout_expires_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:payments_customers, [:account_id])
    create unique_index(:payments_customers, [:provider, :provider_customer_id])

    create table(:payments_subscriptions, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :customer_id,
          references(:payments_customers, type: :binary_id, on_delete: :delete_all),
          null: false

      add :provider, :text, null: false, default: "stripe"
      add :provider_subscription_id, :text, null: false
      add :livemode, :boolean, null: false, default: false
      add :plan_key, :text
      add :status, :text, null: false
      add :provider_status, :text, null: false
      add :currency, :text
      add :presentment_currency, :text
      add :current_period_start, :utc_datetime_usec
      add :current_period_end, :utc_datetime_usec
      add :cancel_at_period_end, :boolean, null: false, default: false
      add :trial_start, :utc_datetime_usec
      add :trial_end, :utc_datetime_usec
      add :pause_collection, :map
      add :latest_invoice_id, :text
      add :past_due_since, :utc_datetime_usec
      add :last_event_id, :text
      add :synced_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:payments_subscriptions, [:provider, :provider_subscription_id])
    create index(:payments_subscriptions, [:account_id, desc: :inserted_at])
    create index(:payments_subscriptions, [:customer_id])

    create unique_index(:payments_subscriptions, [:account_id],
             where: "status NOT IN ('ended', 'incomplete')",
             name: :payments_subscriptions_one_live_per_account_index
           )

    create constraint(:payments_subscriptions, :payments_subscriptions_status_check,
             check:
               "status IN ('trialing', 'active', 'canceling', 'past_due', 'incomplete', 'unpaid', 'paused', 'ended')"
           )

    create table(:payments_subscription_items, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :subscription_id,
          references(:payments_subscriptions, type: :binary_id, on_delete: :delete_all),
          null: false

      add :provider_item_id, :text, null: false
      add :provider_price_id, :text, null: false
      add :role, :text, null: false
      add :quantity, :integer, null: false, default: 1
      add :current_period_start, :utc_datetime_usec
      add :current_period_end, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:payments_subscription_items, [:provider_item_id])
    create index(:payments_subscription_items, [:subscription_id])

    create constraint(:payments_subscription_items, :payments_subscription_items_role_check,
             check: "role IN ('base', 'seat', 'metered', 'addon')"
           )

    create constraint(:payments_subscription_items, :payments_subscription_items_quantity_check,
             check: "quantity >= 0"
           )

    create table(:payments_invoices, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :customer_id,
          references(:payments_customers, type: :binary_id, on_delete: :delete_all),
          null: false

      add :subscription_id,
          references(:payments_subscriptions, type: :binary_id, on_delete: :nilify_all)

      add :provider, :text, null: false, default: "stripe"
      add :provider_invoice_id, :text, null: false
      add :livemode, :boolean, null: false, default: false
      add :status, :text, null: false
      add :currency, :text, null: false
      add :amount_due, :bigint, null: false, default: 0
      add :amount_paid, :bigint, null: false, default: 0
      add :presentment_currency, :text
      add :presentment_amount, :bigint
      add :hosted_invoice_url, :text
      add :invoice_pdf, :text
      add :collection_method, :text
      add :attempt_count, :integer, null: false, default: 0
      add :payment_failed_at, :utc_datetime_usec
      add :next_payment_attempt, :utc_datetime_usec
      add :period_start, :utc_datetime_usec
      add :period_end, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:payments_invoices, [:provider, :provider_invoice_id])
    create index(:payments_invoices, [:account_id, desc: :inserted_at])
    create index(:payments_invoices, [:customer_id])
    create index(:payments_invoices, [:subscription_id])
  end
end
