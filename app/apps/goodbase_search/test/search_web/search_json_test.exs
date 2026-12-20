defmodule GoodBase.SearchWeb.Api.SearchJSONTest do
  use ExUnit.Case, async: true

  alias GoodBase.Search.Result
  alias GoodBase.SearchWeb.Api.SearchJSON

  test "converts adjacent and separated highlights independently for each field" do
    hit = %Result{
      title: "é😀😀中😀",
      subtitle: "a😀a",
      highlights: %{
        title: [%{start: 2, end: 6}, %{start: 6, end: 10}, %{start: 13, end: 17}],
        subtitle: [%{start: 0, end: 1}, %{start: 5, end: 6}]
      }
    }

    assert %{data: [%{highlights: highlights}]} = SearchJSON.results([hit])

    assert highlights == %{
             title: [%{start: 1, end: 3}, %{start: 3, end: 5}, %{start: 6, end: 8}],
             subtitle: [%{start: 0, end: 1}, %{start: 3, end: 4}]
           }
  end

  test "preserves every match in a densely highlighted description" do
    count = 20_000
    ranges = for i <- 0..(count - 1), do: %{start: 5 * i + 4, end: 5 * i + 5}
    hit = %Result{description: String.duplicate("😀a", count), highlights: %{description: ranges}}

    assert %{data: [%{highlights: %{description: converted}}]} = SearchJSON.results([hit])
    assert converted == for(i <- 0..(count - 1), do: %{start: 3 * i + 2, end: 3 * i + 3})
  end
end
