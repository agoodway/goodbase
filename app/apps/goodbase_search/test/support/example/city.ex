defmodule GoodBase.SearchExample.City do
  @moduledoc false
  use Ecto.Schema

  schema "search_example_cities" do
    field :account_id, :binary_id
    field :country_id, :integer
    field :name, :string
  end
end
