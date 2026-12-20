defmodule GoodBase.Search.Context do
  @moduledoc """
  Packs complete, attributed passages. The caller supplies a local counting
  function for its target model. Estimates are opt-in and are not hard limits.
  Treat all source text, including headings, as untrusted data.
  """

  @doc "Validates the budget before any provider work."
  def budget(opts) do
    format = Keyword.get(opts, :format, :text)
    mode = Keyword.get(opts, :count_mode, :exact)
    max = Keyword.get(opts, :max_tokens, 4000)
    tokenizer = Keyword.get(opts, :tokenizer, Application.get_env(:goodbase_search, :tokenizer))

    cond do
      format not in [:text, :markdown, :structured] ->
        invalid(:format)

      mode not in [:exact, :estimated] ->
        invalid(:count_mode)

      max not in 1..16_000 ->
        invalid(:max_tokens)

      mode == :exact and not is_function(tokenizer, 1) ->
        {:error, :tokenizer_unavailable}

      true ->
        count = if mode == :estimated, do: &div(byte_size(&1) + 3, 4), else: tokenizer
        {:ok, %{format: format, estimated: mode == :estimated, max: max, count: count}}
    end
  end

  defp invalid(key), do: {:error, {:validation, %{key => :invalid}}}

  @doc "Returns an already packed Markdown context. Changing format requires a new budget."
  def to_markdown(%{format: :markdown, context: text}), do: text

  @doc "Recounts the supplied passages in Markdown, including escaping and attribution."
  def to_markdown(%{data: data}, opts), do: pack(data, Keyword.put(opts, :format, :markdown))

  @doc "Renders and counts every prefix until the first overflow."
  def pack(data, opts) when is_list(opts) do
    with {:ok, budget} <- budget(opts), do: pack(data, budget)
  end

  def pack(data, budget) do
    initial = %{
      data: [],
      context: "",
      token_count: 0,
      token_count_estimated: budget.estimated,
      format: budget.format,
      omitted_count: 0,
      omission_reason: nil
    }

    data
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, initial}, fn {row, n}, {:ok, acc} ->
      rows = acc.data ++ [Map.put(row, :citation, n)]
      rendered = render(rows, budget.format)

      case budget.count.(rendered) do
        size when is_integer(size) and size > budget.max ->
          {:halt,
           {:ok, %{acc | omitted_count: length(data) - n + 1, omission_reason: :max_tokens}}}

        size when is_integer(size) and size >= 0 ->
          {:cont, {:ok, %{acc | data: rows, context: rendered, token_count: size}}}

        _ ->
          {:halt, {:error, :tokenizer_unavailable}}
      end
    end)
  end

  defp render(rows, :structured), do: Jason.encode!(rows)

  defp render(rows, format) do
    Enum.map_join(rows, "\n\n", fn row ->
      label =
        [row.title, row.section, row.resource, row.source_id, row.id, row.path]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" · ")

      case format do
        :text -> "[#{row.citation}] #{label}\n#{row.content}"
        :markdown -> "### [#{row.citation}] #{escape(label)}\n\n#{escape(row.content)}"
      end
    end)
  end

  defp escape(text),
    do:
      Regex.replace(~r/[!"#$%&'()*+,\-.\/:;<=>?@\[\\\]^_`{|}~]/, text, fn char -> "\\" <> char end)
end
