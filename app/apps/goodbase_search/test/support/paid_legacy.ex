defmodule GoodBase.Search.PaidVectorsTest.Legacy do
  @moduledoc false
  def embedding_model(opts), do: opts[:model]

  def generate(terms, _) do
    send(Application.fetch_env!(:goodbase_search, :legacy_probe), :legacy_request)
    for _ <- terms, do: Pgvector.new([1.0, 2.0])
  end
end
