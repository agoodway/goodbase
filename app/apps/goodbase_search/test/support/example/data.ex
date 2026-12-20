defmodule GoodBase.SearchExample.Data do
  @moduledoc false
  alias GoodBase.Repo

  @doc false
  def create_tables do
    Repo.query!("""
    CREATE TEMP TABLE search_example_customers
      (id serial PRIMARY KEY, account_id uuid, name text, email text, status text, tier text)
    """)

    Repo.query!("""
    CREATE TEMP TABLE search_example_cities
      (id int PRIMARY KEY, account_id uuid, country_id int, name text)
    """)

    :ok
  end

  @doc "Inserts customers, each a map of the columns, for `account_id`."
  def customers(account_id, rows) do
    Repo.insert_all(
      GoodBase.SearchExample.Customer,
      Enum.map(rows, &Map.put(&1, :account_id, account_id))
    )
  end

  @doc "Inserts cities, each `{id, country_id, name}`, for `account_id`."
  def cities(account_id, rows) do
    Repo.insert_all(
      GoodBase.SearchExample.City,
      for(
        {id, country, name} <- rows,
        do: %{id: id, account_id: account_id, country_id: country, name: name}
      )
    )
  end
end
