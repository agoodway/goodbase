defmodule GoodBase.SearchExample.Customers do
  @moduledoc false
  use GoodBase.Search.Resource, schema: GoodBase.SearchExample.Customer

  import Ecto.Query

  alias GoodBase.SearchExample.{Customer, Gate}

  field :name, weight: :high
  field :email, match: :prefix
  filter(:status, :enum, values: [:open, :closed])
  filter(:tier, :enum, values: [:enterprise, :standard])

  display do
    title(:name)
    subtitle(:email)
    badge(:tier)
  end

  expose do
    command_palette(true)
  end

  def query(%{account: %{id: account_id}}) do
    Gate.hold(:customer_query)
    from(c in Customer, where: c.account_id == ^account_id)
  end

  def query(_scope), do: from(c in Customer, where: false)

  def path(%{name: "No page" <> _}), do: nil
  def path(customer), do: "/dashboard/customers/#{customer.id}"
end
