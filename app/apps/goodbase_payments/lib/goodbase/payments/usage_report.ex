defmodule GoodBase.Payments.UsageReport do
  @moduledoc """
  Ecto schema tracking the highest committed `GoodBase.Usage` total already
  reported to Stripe Billing Meters for an `(account_id, usage_key, period)`.
  """
  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          account_id: Ecto.UUID.t() | nil,
          usage_key: String.t() | nil,
          period: DateTime.t() | nil,
          reported_units: non_neg_integer(),
          last_identifier: String.t() | nil,
          pending_delta: non_neg_integer() | nil,
          pending_identifier: String.t() | nil,
          pending_timestamp: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "payments_usage_reports" do
    field :account_id, :binary_id
    field :usage_key, :string
    field :period, :utc_datetime_usec
    field :reported_units, :integer, default: 0
    field :last_identifier, :string
    field :pending_delta, :integer
    field :pending_identifier, :string
    field :pending_timestamp, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Builds a changeset for inserting or advancing a usage report watermark."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(report, attrs) do
    report
    |> cast(attrs, [
      :account_id,
      :usage_key,
      :period,
      :reported_units,
      :last_identifier,
      :pending_delta,
      :pending_identifier,
      :pending_timestamp
    ])
    |> validate_required([:account_id, :usage_key, :period, :reported_units])
    |> validate_number(:reported_units, greater_than_or_equal_to: 0)
    |> validate_number(:pending_delta, greater_than: 0)
    |> unique_constraint([:account_id, :usage_key, :period],
      name: :payments_usage_reports_account_key_period_index
    )
  end
end
