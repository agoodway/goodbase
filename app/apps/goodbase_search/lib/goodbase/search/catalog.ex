defmodule GoodBase.Search.Catalog do
  @moduledoc "Explicitly registered resources and their scope-dependent operation grants."

  @doc "Returns registered modules in configuration order."
  def registered, do: Application.get_env(:goodbase_search, :resources, [])

  @doc "Rejects duplicate public resource names at application startup."
  def validate! do
    names = Enum.map(registered(), & &1.__search__().name)

    case names -- Enum.uniq(names) do
      [] -> :ok
      [name | _] -> raise ArgumentError, "duplicate search resource #{name}"
    end
  end

  @doc "Checks the database capability needed by fuzzy resources without installing extensions."
  def check(resources \\ registered()) do
    fuzzy? =
      Enum.any?(resources, fn resource ->
        Enum.any?(resource.__search__().fields, fn {_, field} ->
          field.fuzzy or field.match == :fuzzy
        end)
      end)

    if fuzzy? and
         GoodBase.Repo.query!("SELECT to_regprocedure('word_similarity(text,text)') IS NULL").rows ==
           [[true]], do: {:error, {:missing_extension, :pg_trgm}}, else: :ok
  end

  @doc "Lists available operations without querying or sampling visible records."
  def resources(scope, consumer) do
    for resource <- registered(),
        definition = resource.__search__(),
        operations = operations(resource, scope, consumer),
        operations != [] do
      filters =
        Map.new(definition.filters, fn {name, {type, values}} ->
          {name, %{type: type, values: values, operators: [:eq]}}
        end)

      %{
        name: definition.name,
        label: definition.label,
        operations: operations,
        filters: filters,
        metadata: metadata(definition, consumer)
      }
    end
  end

  @doc "Intersects the consumer's explicit grants with the current scope's permissions."
  def operations(resource, scope, consumer) do
    grants = Map.get(resource.__search__().exposure, consumer, [])

    Enum.filter(grants, fn
      op when op in [:retrieve, :similar, :get_document, :get_passage] ->
        retrievable?(resource) and resource.available?(scope, :retrieve) and
          (op == :retrieve or resource.available?(scope, op))

      op ->
        resource.available?(scope, op)
    end)
  end

  @doc "A human search index alone is not a declaration of approved retrieval content."
  def retrievable?(resource) do
    case resource.__search__().index do
      %{retrieval: true} = index ->
        index.custom_content or Map.has_key?(resource.__index__(), :retrieval_content)

      _ ->
        false
    end
  end

  @doc "Independent, default-deny grants for hosted handoff, reranking and resource titles."
  def granted?(module, grant) do
    grants = Application.get_env(:goodbase_search, :transmission, %{})
    grant in Map.get(grants, module, [])
  end

  @doc "Returns only metadata declared for the requesting consumer."
  def metadata(definition, :local), do: definition.metadata

  def metadata(definition, consumer),
    do: Map.take(definition.metadata, Map.get(definition.allowlists, consumer, []))
end
