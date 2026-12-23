defmodule GoodBase.Repo.Migrations.CreatePaymentsOrdersAndCredits do
  @moduledoc false
  use Ecto.Migration

  def change do
    create table(:payments_orders, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :customer_id, references(:payments_customers, type: :binary_id, on_delete: :delete_all),
        null: false

      add :provider, :string, null: false, default: "stripe"
      add :provider_checkout_session_id, :string
      add :provider_payment_intent_id, :string
      add :provider_charge_id, :string
      add :livemode, :boolean, null: false, default: false
      add :product_key, :string, null: false
      add :status, :string, null: false, default: "pending"
      add :currency, :string, null: false
      add :amount_total, :bigint, null: false, default: 0
      add :amount_refunded, :bigint, null: false, default: 0
      add :presentment_currency, :string
      add :presentment_amount, :bigint
      add :quantity, :integer, null: false, default: 1
      add :credits_granted, :bigint, null: false, default: 0
      add :receipt_url, :text
      add :paid_at, :utc_datetime_usec
      add :refunded_at, :utc_datetime_usec
      add :disputed_at, :utc_datetime_usec
      add :last_event_id, :string
      add :synced_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create index(:payments_orders, [:account_id, :inserted_at])
    create index(:payments_orders, [:customer_id])

    create unique_index(:payments_orders, [:provider, :provider_checkout_session_id],
             where: "provider_checkout_session_id IS NOT NULL",
             name: :payments_orders_provider_session_uidx
           )

    create unique_index(:payments_orders, [:provider, :provider_payment_intent_id],
             where: "provider_payment_intent_id IS NOT NULL",
             name: :payments_orders_provider_payment_intent_uidx
           )

    create unique_index(:payments_orders, [:provider, :provider_charge_id],
             where: "provider_charge_id IS NOT NULL",
             name: :payments_orders_provider_charge_uidx
           )

    create table(:payments_credit_balances, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :balance, :bigint, null: false, default: 0
      add :lifetime_granted, :bigint, null: false, default: 0
      add :lifetime_consumed, :bigint, null: false, default: 0

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:payments_credit_balances, [:account_id])

    create table(:payments_credit_transactions, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :order_id, references(:payments_orders, type: :binary_id, on_delete: :nilify_all)
      add :kind, :string, null: false
      add :amount, :bigint, null: false
      add :balance_after, :bigint, null: false
      add :idempotency_key, :string, null: false
      add :description, :string
      add :metadata, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:payments_credit_transactions, [:account_id, :inserted_at])

    create unique_index(:payments_credit_transactions, [:account_id, :idempotency_key],
             name: :payments_credit_transactions_account_idempotency_uidx
           )

    create index(:payments_credit_transactions, [:order_id], where: "order_id IS NOT NULL")

    create constraint(:payments_credit_transactions, :amount_must_be_non_zero, check: "amount <> 0")
  end
end
