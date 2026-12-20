defmodule GoodBase.Search.Definition do
  @moduledoc "Compiles interaction settings independently of record presentation callbacks."

  @doc "Validates the resource's declarations while its module is being compiled."
  def build!(module, opts, base) do
    name = Keyword.get_lazy(opts, :name, fn -> default_name(module) end)

    unless is_atom(name) and name not in [nil, true, false],
      do: raise(ArgumentError, "expected an atom resource name")

    label = Keyword.get(opts, :label, Phoenix.Naming.humanize(name))
    unless is_binary(label), do: raise(ArgumentError, "expected a text label")

    pk =
      case base.schema.__schema__(:primary_key) do
        [key] -> key
        _ -> raise ArgumentError, "expected a single primary key"
      end

    display =
      Module.get_attribute(module, :search_display)
      |> Keyword.put_new(:title, elem(hd(base.fields), 0))

    metadata = Module.get_attribute(module, :search_metadata)
    types = metadata_types!(metadata)
    {grants, allowlists} = grants!(Module.get_attribute(module, :search_exposure), types)

    profiles =
      profiles!(Module.get_attribute(module, :search_profiles), Keyword.keys(base.fields))

    sources = Enum.map(metadata, fn {key, _, _, source} -> {key, source} end)
    presentation = Enum.map(display, &display_source!(&1, base))

    definition =
      Map.merge(base, %{
        name: name,
        label: label,
        pk: pk,
        profiles: profiles,
        exposure: grants,
        metadata: types,
        allowlists: allowlists
      })

    {definition, presentation, Enum.map(sources, &display_source!(&1, base))}
  end

  # Resource.__before_compile__/1 supplies the declaring module, never a request value.
  # sobelow_skip ["DOS.StringToAtom"]
  defp default_name(module), do: module |> Phoenix.Naming.resource_name() |> String.to_atom()

  defp display_source!({key, source}, base) when is_atom(source) do
    path =
      case Keyword.fetch(base.fields, source) do
        {:ok, field} -> field.source
        :error -> source
      end

    if is_function(path) or (is_atom(path) and path not in base.schema.__schema__(:fields)),
      do: raise(ArgumentError, "declare a display function for #{inspect(source)}")

    display_path!({key, path}, base.schema)
  end

  defp display_source!(entry, base), do: display_path!(entry, base.schema)

  defp display_path!({_, path} = entry, schema) when is_list(path) do
    {field, associations} = List.pop_at(path, -1)
    owner = Enum.reduce(associations, schema, &singular_association!/2)

    unless field in owner.__schema__(:fields),
      do:
        raise(ArgumentError, "unknown presentation field #{inspect(field)} on #{inspect(owner)}")

    entry
  end

  defp display_path!(entry, _), do: entry

  defp singular_association!(name, parent) do
    case parent.__schema__(:association, name) do
      %{cardinality: :one, related: related} ->
        related

      _ ->
        raise ArgumentError,
              "display and metadata require a singular association: #{inspect(name)}"
    end
  end

  defp profiles!(entries, names) do
    defaults = %{listing: [], typeahead: [], command_palette: []}

    if length(Enum.uniq_by(entries, &elem(&1, 0))) != length(entries),
      do: raise(ArgumentError, "duplicate profile")

    Map.new(Map.merge(defaults, Map.new(entries)), fn {key, opts} ->
      fields = Keyword.get(opts, :fields, names)

      unless is_atom(key) and is_list(fields) and fields != [] and fields -- names == [],
        do: raise(ArgumentError, "invalid fields for profile #{inspect(key)}: #{inspect(fields)}")

      unless Keyword.get(opts, :limit, 1) in 1..100 and Keyword.get(opts, :min_chars, 1) in 1..500,
        do: raise(ArgumentError, "invalid bounds for profile #{inspect(key)}")

      {key, %{fields: fields, limit: opts[:limit], min_chars: opts[:min_chars]}}
    end)
  end

  defp metadata_types!(entries) do
    Enum.reduce(entries, %{}, fn {key, type, nullable, _}, acc ->
      unless is_atom(key) and type in [:string, :number, :integer, :boolean] and
               is_boolean(nullable) and not Map.has_key?(acc, key),
             do: raise(ArgumentError, "invalid metadata declaration #{inspect(key)}")

      Map.put(acc, key, %{type: type, nullable: nullable})
    end)
  end

  defp grants!(entries, types) do
    Enum.reduce(entries, {%{}, %{}}, fn {consumer, value}, {grants, lists} ->
      allowed =
        if consumer in [:command_palette, :global_search],
          do: [:search],
          else: [:search, :suggest, :resolve]

      opts =
        case value do
          true -> [only: allowed]
          false -> [only: []]
          opts -> Keyword.validate!(opts, [:only, :metadata])
        end

      operations = Keyword.fetch!(opts, :only)
      keys = Keyword.get(opts, :metadata, [])

      unless operations -- (allowed ++ explicit(consumer)) == [] and keys -- Map.keys(types) == [],
        do: raise(ArgumentError, "invalid exposure for #{consumer}")

      {Map.put(grants, consumer, operations), Map.put(lists, consumer, keys)}
    end)
  end

  defp explicit(:api), do: [:retrieve, :similar]

  defp explicit(consumer) when consumer in [:support, :mcp],
    do: [:retrieve, :similar, :get_document, :get_passage]

  defp explicit(_), do: []
end
