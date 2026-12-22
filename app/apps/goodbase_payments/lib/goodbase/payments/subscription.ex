defmodule GoodBase.Payments.Subscription do
  @moduledoc """
  Mirrors a recurring subscription for a GoodBase account.

  A partial unique index (`payments_subscriptions_one_live_per_account_index`)
  enforces at most one live subscription (`status` not in `[:ended, :incomplete]`)
  per account.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias GoodBase.Accounts.Account
  alias GoodBase.Payments.{Customer, Invoice, Status, SubscriptionItem}

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @fields [
    :account_id,
    :customer_id,
    :provider,
    :provider_subscription_id,
    :livemode,
    :plan_key,
    :status,
    :provider_status,
    :currency,
    :presentment_currency,
    :current_period_start,
    :current_period_end,
    :cancel_at_period_end,
    :trial_start,
    :trial_end,
    :pause_collection,
    :latest_invoice_id,
    :past_due_since,
    :last_event_id,
    :synced_at
  ]

  schema "payments_subscriptions" do
    field :provider, :string, default: "stripe"
    field :provider_subscription_id, :string
    field :livemode, :boolean, default: false
    field :plan_key, :string
    field :status, Ecto.Enum, values: Status.statuses()
    field :provider_status, :string
    field :currency, :string
    field :presentment_currency, :string
    field :current_period_start, :utc_datetime_usec
    field :current_period_end, :utc_datetime_usec
    field :cancel_at_period_end, :boolean, default: false
    field :trial_start, :utc_datetime_usec
    field :trial_end, :utc_datetime_usec
    field :pause_collection, :map
    field :latest_invoice_id, :string
    field :past_due_since, :utc_datetime_usec
    field :last_event_id, :string
    field :synced_at, :utc_datetime_usec

    belongs_to :account, Account
    belongs_to :customer, Customer
    has_many :items, SubscriptionItem, foreign_key: :subscription_id
    has_many :invoices, Invoice, foreign_key: :subscription_id

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Builds a changeset for inserting or updating a mirrored subscription."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(subscription, attrs) do
    subscription
    |> cast(attrs, @fields)
    |> validate_required([
      :account_id,
      :customer_id,
      :provider,
      :provider_subscription_id,
      :livemode,
      :status,
      :provider_status
    ])
    |> update_change(:currency, &normalize_currency/1)
    |> update_change(:presentment_currency, &normalize_currency/1)
    |> unique_constraint([:provider, :provider_subscription_id])
    |> unique_constraint(:account_id, name: :payments_subscriptions_one_live_per_account_index)
    |> check_constraint(:status, name: :payments_subscriptions_status_check)
  end

  defp normalize_currency(nil), do: nil
  defp normalize_currency(currency), do: currency |> String.trim() |> String.downcase()
end
