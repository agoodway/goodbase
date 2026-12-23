defmodule GoodBase.Payments.Customer do
  @moduledoc """
  Mirrors a billing provider customer for a single GoodBase account.

  Each account has at most one customer record (`account_id` is unique). The
  provider holds authoritative tax IDs and billing addresses; this table stores
  the display snapshot and locked billing currency.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias GoodBase.Accounts.Account
  alias GoodBase.Payments.{Invoice, Subscription}

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @fields [
    :account_id,
    :provider,
    :provider_customer_id,
    :livemode,
    :email,
    :name,
    :currency,
    :deleted_at,
    :open_checkout_session_id,
    :open_checkout_url,
    :open_checkout_fingerprint,
    :open_checkout_expires_at
  ]

  schema "payments_customers" do
    field :provider, :string, default: "stripe"
    field :provider_customer_id, :string
    field :livemode, :boolean, default: false
    field :email, :string
    field :name, :string
    field :currency, :string
    field :deleted_at, :utc_datetime_usec
    field :open_checkout_session_id, :string
    field :open_checkout_url, :string
    field :open_checkout_fingerprint, :string
    field :open_checkout_expires_at, :utc_datetime_usec

    belongs_to :account, Account
    has_many :subscriptions, Subscription, foreign_key: :customer_id
    has_many :invoices, Invoice, foreign_key: :customer_id

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Builds a changeset for inserting or updating a mirrored customer."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(customer, attrs) do
    customer
    |> cast(attrs, @fields)
    |> validate_required([:account_id, :provider, :provider_customer_id, :livemode])
    |> update_change(:currency, &normalize_currency/1)
    |> unique_constraint(:account_id)
    |> unique_constraint([:provider, :provider_customer_id])
  end

  defp normalize_currency(nil), do: nil
  defp normalize_currency(currency), do: currency |> String.trim() |> String.downcase()
end
