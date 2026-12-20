defmodule GoodBase.Search.PaidVectorsTest.Customers do
  @moduledoc false
  use GoodBase.Search.Resource, schema: GoodBase.SearchExample.Customer
  import Ecto.Query
  alias GoodBase.SearchExample.Customer
  field :name

  index do
    track(:explicit)
    sync(:sync)
    retrieval(true)
    content(& &1.name)
    retrieval_content(& &1.email)
    embeddings(true)
  end

  def query(scope) do
    from c in Customer, where: c.account_id == ^scope.account.id and ^scope.owner?
  end
end
