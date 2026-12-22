defmodule GoodBase.Payments.CreditBalance do
  @moduledoc """
  Authoritative per-account prepaid credit balance (`payments_credit_balances`).

  Every balance mutation acquires a row-level `FOR UPDATE` lock inside a
  database transaction and inserts a matching `GoodBase.Payments.CreditTransaction`
  so `balance` always equals the sum of ledger entries.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias GoodBase.Accounts.Account

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          account_id: Ecto.UUID.t() | nil,
          balance: integer(),
          lifetime_granted: non_neg_integer(),
          lifetime_consumed: non_neg_integer(),
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "payments_credit_balances" do
    belongs_to :account, Account

    field :balance, :integer, default: 0
    field :lifetime_granted, :integer, default: 0
    field :lifetime_consumed, :integer, default: 0

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Builds a changeset for inserting or updating an account credit balance."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(credit_balance, attrs) do
    credit_balance
    |> cast(attrs, [:account_id, :balance, :lifetime_granted, :lifetime_consumed])
    |> validate_required([:account_id, :balance, :lifetime_granted, :lifetime_consumed])
    |> validate_number(:lifetime_granted, greater_than_or_equal_to: 0)
    |> validate_number(:lifetime_consumed, greater_than_or_equal_to: 0)
    |> unique_constraint(:account_id)
    |> foreign_key_constraint(:account_id)
  end
end
