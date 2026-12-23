defmodule GoodBase.Payments.Invoice do
  @moduledoc """
  Mirrors provider invoices for billing history and failed-payment recovery.

  Amounts are stored in minor units in both the billing currency (`currency`)
  and, when Adaptive Pricing applies, the customer's presentment currency
  (`presentment_currency` / `presentment_amount`).
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias GoodBase.Accounts.Account
  alias GoodBase.Payments.{Customer, Subscription}

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @fields [
    :account_id,
    :customer_id,
    :subscription_id,
    :provider,
    :provider_invoice_id,
    :livemode,
    :status,
    :currency,
    :amount_due,
    :amount_paid,
    :presentment_currency,
    :presentment_amount,
    :hosted_invoice_url,
    :invoice_pdf,
    :collection_method,
    :attempt_count,
    :payment_failed_at,
    :next_payment_attempt,
    :period_start,
    :period_end
  ]

  schema "payments_invoices" do
    field :provider, :string, default: "stripe"
    field :provider_invoice_id, :string
    field :livemode, :boolean, default: false
    field :status, :string
    field :currency, :string
    field :amount_due, :integer, default: 0
    field :amount_paid, :integer, default: 0
    field :presentment_currency, :string
    field :presentment_amount, :integer
    field :hosted_invoice_url, :string
    field :invoice_pdf, :string
    field :collection_method, :string
    field :attempt_count, :integer, default: 0
    field :payment_failed_at, :utc_datetime_usec
    field :next_payment_attempt, :utc_datetime_usec
    field :period_start, :utc_datetime_usec
    field :period_end, :utc_datetime_usec

    belongs_to :account, Account
    belongs_to :customer, Customer
    belongs_to :subscription, Subscription

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Builds a changeset for inserting or updating a mirrored invoice."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(invoice, attrs) do
    invoice
    |> cast(attrs, @fields)
    |> validate_required([
      :account_id,
      :customer_id,
      :provider,
      :provider_invoice_id,
      :livemode,
      :status,
      :currency
    ])
    |> update_change(:currency, &normalize_currency/1)
    |> update_change(:presentment_currency, &normalize_currency/1)
    |> validate_number(:attempt_count, greater_than_or_equal_to: 0)
    |> unique_constraint([:provider, :provider_invoice_id])
  end

  defp normalize_currency(nil), do: nil
  defp normalize_currency(currency), do: currency |> String.trim() |> String.downcase()
end
