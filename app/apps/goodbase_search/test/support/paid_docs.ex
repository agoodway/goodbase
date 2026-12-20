defmodule GoodBase.Search.PaidVectorsTest.Docs do
  @moduledoc false
  use GoodBase.Search.Collection, name: :paid_docs, sync: :sync

  retrieval do
    embeddings(true)
  end

  def authorized?(_), do: true
  def can_write?(_, _), do: true
end
