defmodule GoodBase.Payments.CreditTransaction do
  @moduledoc """
  Immutable append-only prepaid credit ledger entry (`payments_credit_transactions`).

  Uniqueness on `(account_id, idempotency_key)` guarantees webhook replays and
  retried consumption calls never double-grant or double-deduct credits.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias GoodBase.Accounts.Account
  alias GoodBase.Payments.Order

  @kinds [:purchase, :bonus, :consume, :grant, :adjustment, :refund, :expire]

  @type kind :: :purchase | :bonus | :consume | :grant | :adjustment | :refund | :expire

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          account_id: Ecto.UUID.t() | nil,
          order_id: Ecto.UUID.t() | nil,
          kind: kind() | nil,
          amount: integer() | nil,
          balance_after: integer() | nil,
          idempotency_key: String.t() | nil,
          description: String.t() | nil,
          metadata: map(),
          inserted_at: DateTime.t() | nil
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "payments_credit_transactions" do
    belongs_to :account, Account
    belongs_to :order, Order

    field :kind, Ecto.Enum, values: @kinds
    field :amount, :integer
    field :balance_after, :integer
    field :idempotency_key, :string
    field :description, :string
    field :metadata, :map, default: %{}

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "Returns the supported credit transaction kinds."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "Builds a changeset for inserting an immutable credit ledger entry."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(transaction, attrs) do
    transaction
    |> cast(attrs, [
      :account_id,
      :order_id,
      :kind,
      :amount,
      :balance_after,
      :idempotency_key,
      :description,
      :metadata
    ])
    |> validate_required([:account_id, :kind, :amount, :balance_after, :idempotency_key])
    |> validate_non_zero(:amount)
    |> validate_length(:idempotency_key, min: 1, max: 255)
    |> unique_constraint(:idempotency_key,
      name: :payments_credit_transactions_account_idempotency_uidx
    )
    |> foreign_key_constraint(:account_id)
    |> foreign_key_constraint(:order_id)
  end

  defp validate_non_zero(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      if value == 0, do: [{field, "must not be zero"}], else: []
    end)
  end
end
