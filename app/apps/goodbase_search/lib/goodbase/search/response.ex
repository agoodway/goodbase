defmodule GoodBase.Search.Response do
  @moduledoc "A bounded page. Grouped pages keep continuation and failure status on each group."
  defstruct results: [],
            groups: [],
            next_after: nil,
            has_more?: false,
            partial?: false,
            warnings: []
end
