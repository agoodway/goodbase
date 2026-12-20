defmodule GoodBase.Spending.Execution do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "spending_executions" do
    field :category, :string
    field :account_id, :binary_id
    field :user_id, :binary_id
    field :membership_id, :binary_id
    field :service_account_id, :binary_id
    field :service_generation, :integer
    field :operation, :string
    field :origin, :binary
    field :binding, :binary
    field :ceilings, :map
  end
end
