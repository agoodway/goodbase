defmodule GoodBase.Search.Result do
  @moduledoc "Plain presentation data. Highlight ranges are half-open UTF-8 byte offsets."
  alias GoodBase.Search.Catalog

  defstruct [
    :resource,
    :id,
    :title,
    :subtitle,
    :description,
    :icon,
    :image,
    :badge,
    :path,
    :score,
    metadata: %{},
    highlights: %{}
  ]

  @doc "Presents a batch of ranked records using only the consumer's declared metadata."
  def present(rows, resource, consumer, term) do
    definition = resource.__search__()
    {display, sources} = resource.__presentation__()
    allowed = Catalog.metadata(definition, consumer)
    sources = Keyword.take(sources, Map.keys(allowed))
    preloads = for {_, [_, _ | _] = path} <- display ++ sources, do: preload(path)
    records = rows |> Enum.map(& &1.record) |> GoodBase.Repo.preload(preloads, log: false)
    pattern = if term != "", do: Regex.compile!(Regex.escape(term), "iu")

    Enum.zip_with(rows, records, fn row, record ->
      attrs = attributes(display, resource, record)

      result = struct!(__MODULE__, attrs)

      %{
        result
        | resource: definition.name,
          id: to_string(Map.fetch!(record, definition.pk)),
          score: row.score,
          metadata: metadata(record, sources, allowed),
          highlights: highlights(attrs, pattern)
      }
    end)
  end

  defp attributes(display, resource, record) do
    display
    |> Map.new(fn {key, source} -> {key, text(value(record, source))} end)
    |> Map.put_new_lazy(:path, fn ->
      if function_exported?(resource, :path, 1), do: text(resource.path(record))
    end)
  end

  defp metadata(record, sources, allowed) do
    Map.new(sources, fn {key, source} ->
      value = value(record, source)

      unless valid?(allowed[key], value),
        do: raise(ArgumentError, "invalid metadata value for #{key}")

      {key, value}
    end)
  end

  defp valid?(%{nullable: nullable}, nil), do: nullable
  defp valid?(%{type: :boolean}, value), do: is_boolean(value)
  defp valid?(%{type: :number}, value), do: is_number(value)
  defp valid?(%{type: :integer}, value), do: is_integer(value)
  defp valid?(%{type: :string}, value), do: is_binary(value)

  defp preload([_]), do: []
  defp preload([key | rest]), do: {key, List.wrap(preload(rest))}
  defp value(record, fun) when is_function(fun, 1), do: fun.(record)
  defp value(_, literal) when is_binary(literal), do: literal
  defp value(record, key) when is_atom(key), do: Map.fetch!(record, key)
  defp value(nil, _), do: nil
  defp value(record, []), do: record
  defp value(record, [key | rest]), do: value(Map.fetch!(record, key), rest)
  defp text(nil), do: nil
  defp text(value), do: to_string(value)

  defp highlights(_, nil), do: %{}

  defp highlights(attrs, pattern) do
    for key <- [:title, :subtitle, :description],
        text = attrs[key],
        matches = Regex.scan(pattern, text, return: :index),
        matches != [],
        into: %{} do
      {key, Enum.map(matches, fn [{start, size}] -> %{start: start, end: start + size} end)}
    end
  end
end
