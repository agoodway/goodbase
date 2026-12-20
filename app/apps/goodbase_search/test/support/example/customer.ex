defmodule GoodBase.SearchExample.Customer do
  @moduledoc false
  use Ecto.Schema

  schema "search_example_customers" do
    field :account_id, :binary_id
    field :name, :string
    field :email, :string
    field :status, :string
    field :tier, :string
  end
end
