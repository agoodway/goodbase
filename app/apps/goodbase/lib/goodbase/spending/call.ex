defmodule GoodBase.Spending.Call do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "spending_calls" do
    field :category, :string
    field :profile_id, :binary_id
    field :execution_id, :binary_id
    field :effect, :binary
    field :digest, :binary
    field :period, :date
    field :state, :string
    field :revision, :integer, default: 1
    field :quote, :map
    field :allocations, {:array, :string}
    field :units, :map
    field :evidence, :string
    field :due_at, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec
  end
end
