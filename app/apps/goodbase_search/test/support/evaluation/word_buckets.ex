defmodule GoodBase.SearchExample.WordBuckets do
  @moduledoc false
  @behaviour Torus.Embedding
  def embedding_model(_), do: "word-buckets-v1"

  def generate(texts, _) do
    for text <- texts do
      counts =
        String.downcase(text)
        |> String.split(~r/\W+/u, trim: true)
        |> Enum.frequencies_by(&:erlang.phash2(&1, 384))

      Pgvector.new(for i <- 0..383, do: Map.get(counts, i, 0))
    end
  end
end
