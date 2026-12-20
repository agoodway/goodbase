defmodule GoodBase.SearchExample.Cities do
  @moduledoc false
  use GoodBase.Search.Resource, schema: GoodBase.SearchExample.City

  import Ecto.Query

  alias GoodBase.SearchExample.{City, Gate}

  field :name
  filter(:country_id, :integer)

  display do
    title(&title/1)
  end

  def query(%{account: %{id: account_id}}) do
    Gate.hold(:query)
    from(c in City, where: c.account_id == ^account_id)
  end

  def title(city) do
    Gate.hold({:title, city.id})
    city.name
  end
end
