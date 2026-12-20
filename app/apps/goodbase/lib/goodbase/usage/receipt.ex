defmodule GoodBase.Usage.Receipt do
  @moduledoc "Durable idempotency record bound to the original window, including after reset."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "usage_receipts" do
    field :account_id, :binary_id
    field :window_id, :binary_id
    field :key, :string
    field :event_id, :string
    field :units, :integer
    field :actual_units, :integer
    field :kind, :string
    field :state, :string
    field :expires_at, :utc_datetime_usec
  end
end
