defmodule GoodBase.Payments.Order do
  @moduledoc """
  Mirrored one-time purchase (`payments_orders`), covering Checkout `mode: "payment"`
  orders, credit-pack purchases, refunds, and charge disputes.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias GoodBase.Accounts.Account
  alias GoodBase.Payments.{Customer, Money}

  @statuses [:pending, :paid, :refunded, :partially_refunded, :disputed, :failed]

  @type status :: :pending | :paid | :refunded | :partially_refunded | :disputed | :failed

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          account_id: Ecto.UUID.t() | nil,
          customer_id: Ecto.UUID.t() | nil,
          provider: String.t(),
          provider_checkout_session_id: String.t() | nil,
          provider_payment_intent_id: String.t() | nil,
          provider_charge_id: String.t() | nil,
          livemode: boolean(),
          product_key: String.t() | nil,
          status: status(),
          currency: String.t() | nil,
          amount_total: integer(),
          amount_refunded: integer(),
          presentment_currency: String.t() | nil,
          presentment_amount: integer() | nil,
          quantity: pos_integer(),
          credits_granted: non_neg_integer(),
          receipt_url: String.t() | nil,
          paid_at: DateTime.t() | nil,
          refunded_at: DateTime.t() | nil,
          disputed_at: DateTime.t() | nil,
          last_event_id: String.t() | nil,
          synced_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "payments_orders" do
    belongs_to :account, Account
    belongs_to :customer, Customer

    field :provider, :string, default: "stripe"
    field :provider_checkout_session_id, :string
    field :provider_payment_intent_id, :string
    field :provider_charge_id, :string
    field :livemode, :boolean, default: false
    field :product_key, :string
    field :status, Ecto.Enum, values: @statuses, default: :pending
    field :currency, :string
    field :amount_total, :integer, default: 0
    field :amount_refunded, :integer, default: 0
    field :presentment_currency, :string
    field :presentment_amount, :integer
    field :quantity, :integer, default: 1
    field :credits_granted, :integer, default: 0
    field :receipt_url, :string
    field :paid_at, :utc_datetime_usec
    field :refunded_at, :utc_datetime_usec
    field :disputed_at, :utc_datetime_usec
    field :last_event_id, :string
    field :synced_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Returns the valid one-time order status atoms."
  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @doc "Builds a changeset for inserting or updating a mirrored one-time order."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(order, attrs) do
    order
    |> cast(attrs, [
      :account_id,
      :customer_id,
      :provider,
      :provider_checkout_session_id,
      :provider_payment_intent_id,
      :provider_charge_id,
      :livemode,
      :product_key,
      :status,
      :currency,
      :amount_total,
      :amount_refunded,
      :presentment_currency,
      :presentment_amount,
      :quantity,
      :credits_granted,
      :receipt_url,
      :paid_at,
      :refunded_at,
      :disputed_at,
      :last_event_id,
      :synced_at
    ])
    |> validate_required([
      :account_id,
      :customer_id,
      :provider,
      :product_key,
      :status,
      :currency,
      :amount_total,
      :amount_refunded,
      :quantity,
      :credits_granted
    ])
    |> normalize_currency(:currency)
    |> normalize_currency(:presentment_currency)
    |> validate_number(:amount_total, greater_than_or_equal_to: 0)
    |> validate_number(:amount_refunded, greater_than_or_equal_to: 0)
    |> validate_number(:quantity, greater_than: 0)
    |> validate_number(:credits_granted, greater_than_or_equal_to: 0)
    |> unique_constraint(:provider_checkout_session_id,
      name: :payments_orders_provider_session_uidx
    )
    |> unique_constraint(:provider_payment_intent_id,
      name: :payments_orders_provider_payment_intent_uidx
    )
    |> unique_constraint(:provider_charge_id, name: :payments_orders_provider_charge_uidx)
    |> foreign_key_constraint(:account_id)
    |> foreign_key_constraint(:customer_id)
  end

  defp normalize_currency(changeset, field) do
    update_change(changeset, field, fn
      value when is_binary(value) -> Money.normalize_currency(value)
      other -> other
    end)
  end
end
