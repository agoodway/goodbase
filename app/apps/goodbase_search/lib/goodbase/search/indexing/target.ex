defmodule GoodBase.Search.Indexing.Target do
  @moduledoc "Uniform view of indexed resources and collections for the indexing pipeline."

  @enforce_keys [
    :kind,
    :module,
    :key,
    :sync,
    :freshness,
    :retrieval,
    :chunk_by,
    :definition_version
  ]
  defstruct @enforce_keys ++
              [
                :index,
                :schema,
                :pk,
                :label,
                :excluded_source_id,
                embeddings: false,
                external_embedding: false,
                exposure: %{},
                metadata: []
              ]

  @doc "Builds a target for an indexed resource or a collection, or returns nil."
  def new(module) when is_atom(module) do
    cond do
      not Code.ensure_loaded?(module) ->
        nil

      function_exported?(module, :__collection__, 0) ->
        definition = module.__collection__()

        %__MODULE__{
          kind: :collection,
          module: module,
          key: Atom.to_string(definition.name),
          label: definition.label,
          sync: definition.sync,
          freshness: definition.freshness,
          retrieval: definition.retrieval != nil,
          embeddings: definition.retrieval[:embeddings] == true,
          external_embedding: definition.retrieval[:external_embedding] == true,
          chunk_by: definition.chunk_by,
          exposure: definition.exposure,
          metadata: definition.metadata,
          definition_version: "collection-#{inspect(definition.chunk_by)}"
        }

      function_exported?(module, :__search__, 0) ->
        case module.__search__() do
          %{index: %{} = index} = definition ->
            %__MODULE__{
              kind: :resource,
              module: module,
              key: Atom.to_string(definition.name),
              label: definition.label,
              index: index,
              schema: definition.schema,
              pk: definition.pk,
              sync: index.sync,
              freshness: index.freshness,
              retrieval: index.retrieval,
              embeddings: index.embeddings,
              external_embedding: index.external_embedding,
              chunk_by: index.chunk_by,
              exposure: Map.new(definition.exposure, fn {key, ops} -> {key, :search in ops} end),
              metadata: index.metadata,
              definition_version: index.definition_version
            }

          _ ->
            nil
        end

      true ->
        nil
    end
  end

  def new(_), do: nil

  @doc "Like new/1, raising for modules that are not indexed."
  def new!(module) do
    new(module) ||
      raise ArgumentError, "#{inspect(module)} is not an indexed resource or collection"
  end

  @doc "Registered indexed resources and collections, in configuration order."
  def registered do
    resources = Application.get_env(:goodbase_search, :resources, [])
    collections = Application.get_env(:goodbase_search, :collections, [])
    Enum.flat_map(resources ++ collections, &List.wrap(new(&1)))
  end

  @doc "Registered targets whose writes rely on the background drain."
  def async do
    Enum.filter(registered(), &(&1.sync == :async))
  end
end
