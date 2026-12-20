defmodule GoodBase.Search.ContextTest do
  use ExUnit.Case, async: true
  alias GoodBase.Search.Context

  @row %{
    resource: :docs,
    title: "A **title**",
    section: "<tag>",
    path: "/a",
    id: "3:0",
    source_id: "a",
    version: 3,
    content: "Æ\n[go](link)"
  }

  for format <- [:text, :markdown, :structured] do
    test "#{format} counts final bytes with a byte tokenizer and stops at the first overflow" do
      opts = [format: unquote(format), tokenizer: &byte_size/1]
      rows = [@row, %{@row | id: "3:1", content: String.duplicate("é", 50)}]
      assert {:ok, full} = Context.pack(rows, opts)
      size = byte_size(full.context)
      assert size == full.token_count
      assert {:ok, ^full} = Context.pack(rows, [max_tokens: size] ++ opts)

      assert {:ok, one} =
               Context.pack(rows ++ [%{@row | content: "x"}], [max_tokens: size - 1] ++ opts)

      assert [%{citation: 1}] = one.data
      assert one.omitted_count == 2
      assert one.token_count == byte_size(one.context)

      assert {:ok, %{context: "", data: [], omitted_count: 1, omission_reason: :max_tokens}} =
               Context.pack([%{@row | content: "x"}], [max_tokens: 2] ++ opts)

      assert {:error, :tokenizer_unavailable} =
               Context.pack(rows, tokenizer: nil, format: unquote(format))

      assert {:ok, %{token_count_estimated: true}} =
               Context.pack(rows, count_mode: :estimated, format: unquote(format))
    end
  end
end
