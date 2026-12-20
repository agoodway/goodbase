defmodule GoodBase.Search.Chunker do
  @moduledoc """
  A product chunker returns ordered passages, e.g. speaker turns with timestamps.
  Optional UTF-8 byte offsets are inclusive at the start and exclusive at the end.
  """
  @callback chunk(String.t(), keyword()) :: [
              %{
                required(:text) => String.t(),
                optional(:section) => String.t(),
                optional(:start) => non_neg_integer(),
                optional(:end) => non_neg_integer()
              }
            ]
end
