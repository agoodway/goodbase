defmodule GoodBase.Search do
  @moduledoc """
  Direct PostgreSQL search on authorized Ecto listings. Builders only add
  predicates. Validate untrusted input with `normalize/3` before composition.
  """
  import Ecto.Query
  require Torus

  alias GoodBase.Search.{
    Execution,
    Indexed,
    Indexing,
    Input,
    Maintenance,
    Metrics,
    Resource,
    Retrieval
  }

  @doc "Lists the registered resources available to a consumer under the given scope."
  defdelegate resources(scope, consumer), to: GoodBase.Search.Catalog

  @doc """
  Searches one resource, several grouped resources, or all globally exposed
  resources. Direct search is the default even for indexed resources;
  `mode: :indexed` ranks indexed resources and collections in one flat list.
  """
  def search(scope, term, opts \\ []) do
    Metrics.measure(:query, %{}, fn ->
      if Keyword.keyword?(opts) and opts[:mode] == :indexed,
        do: Indexed.search(scope, term, opts),
        else: Execution.run(:search, scope, term, opts)
    end)
  end

  @doc """
  Returns keyword rows for existing callers. Specify `:strategy` or a context
  option to receive a cited response. Exact budgets require a local `:tokenizer`;
  pass `count_mode: :estimated` to opt into approximate counts.
  """
  def retrieve(scope, question, opts \\ []) do
    if Keyword.keyword?(opts) and
         Keyword.keys(opts) -- [:resource, :resources, :filters, :consumer, :limit] != [],
       do: Retrieval.retrieve(scope, question, opts),
       else: Indexed.retrieve(scope, question, opts)
  end

  @doc "Finds related records from text, a record or `{:id, source_id}` under current access."
  def similar(scope, seed, opts \\ []), do: Retrieval.similar(scope, seed, opts)

  @doc "Reopens the exact active passage and optional authorized neighbors."
  def get_passage(scope, citation, opts \\ []), do: Retrieval.expand(scope, citation, opts)

  @doc "Reads the current approved chunks of a visible document."
  def get_document(scope, resource, id, opts \\ []),
    do: Retrieval.document(scope, resource, id, opts)

  @doc "Like retrieve/3, raising on error."
  def retrieve!(scope, question, opts \\ []), do: unwrap!(retrieve(scope, question, opts))

  @doc """
  Requests indexing. `index(Resource, record, opts)` runs inside the product's
  authorized write; `index(scope, Collection, document)` creates or replaces a
  collection document after `can_write?/2`. Pass `sync: true` to publish in the
  caller's transaction.
  """
  def index(resource_or_scope, record_or_collection, opts_or_document \\ [])

  def index(scope, collection, document)
      when is_atom(collection) and is_map(document) and not is_struct(document),
      do: Indexing.put(scope, collection, document)

  def index(resource, record, opts) when is_atom(resource),
    do: Indexing.index(resource, record, opts)

  @doc "Requests indexing for several records in one transaction."
  def index_many(resource, records, opts \\ []), do: Indexing.index_many(resource, records, opts)

  @doc "Removes records or IDs of a resource, or `delete(scope, Collection, id)` a collection document."
  def delete(resource, records), do: Indexing.delete(resource, records)
  def delete(scope, collection, id), do: Indexing.remove(scope, collection, id)

  @doc "Requests a fresh pass for resource IDs from current data."
  def refresh(resource, ids), do: Indexing.refresh(resource, ids)

  @doc "Starts or resumes a checkpointed backfill of every source record."
  def reindex(module, opts \\ []), do: Maintenance.reindex(module, opts)

  @doc "Like index/3, raising on error."
  def index!(resource_or_scope, record_or_collection, opts_or_document \\ []),
    do: unwrap!(index(resource_or_scope, record_or_collection, opts_or_document))

  @doc "Like index_many/3, raising on error."
  def index_many!(resource, records, opts \\ []), do: unwrap!(index_many(resource, records, opts))

  @doc "Like delete/2, raising on error."
  def delete!(resource, records), do: unwrap!(delete(resource, records))

  @doc "Like delete/3, raising on error."
  def delete!(scope, collection, id), do: unwrap!(delete(scope, collection, id))

  @doc "Like refresh/2, raising on error."
  def refresh!(resource, ids), do: unwrap!(refresh(resource, ids))

  @doc "Returns bounded typeahead results for one resource."
  def suggest(scope, term, opts), do: Execution.run(:suggest, scope, term, opts)

  @doc "Resolves up to 100 visible IDs in request order under the picker's current filters."
  def resolve(scope, resource, ids, opts \\ []), do: Execution.resolve(scope, resource, ids, opts)

  @doc "Like search/3, raising on error."
  def search!(scope, term, opts \\ []), do: unwrap!(search(scope, term, opts))

  @doc "Like suggest/3, raising on error."
  def suggest!(scope, term, opts), do: unwrap!(suggest(scope, term, opts))

  @doc "Like resolve/4, raising on error."
  def resolve!(scope, resource, ids, opts \\ []), do: unwrap!(resolve(scope, resource, ids, opts))

  defp unwrap!({:ok, response}), do: response
  defp unwrap!({:error, reason}), do: raise(ArgumentError, "search failed: #{inspect(reason)}")

  @doc "Validates and casts a resource's term and declared equality filters without querying."
  def normalize(resource, term, opts \\ []) do
    case Keyword.validate(opts, [:filters, :profile]) do
      {:ok, opts} -> Input.normalize(resource, term, opts)
      {:error, keys} -> {:error, {:validation, %{options: keys}}}
    end
  end

  @doc "Builds a listing from the resource's query/1. Invalid direct input raises ArgumentError."
  def query(scope, resource, input) do
    scope |> resource.query() |> Ecto.Queryable.to_query() |> filter(input, resource)
  end

  @doc """
  Adds matching predicates to an already authorized query. The resource form
  reuses field declarations only. It does not apply the resource's query/1.

      visible_customers |> GoodBase.Search.filter("acm", [:name, :email])

  Blank terms leave the listing intact. Invalid direct input raises ArgumentError.
  """
  def filter(%Ecto.Query{from: %{source: {_, schema}}} = query, input, fields)
      when not is_nil(schema) do
    definition = definition!(schema, fields)
    {term, filters} = input!(input, fields)

    query =
      Enum.reduce(filters, query, fn {key, value}, acc ->
        where(acc, [r], field(r, ^key) == ^value)
      end)

    if term == "" do
      query
    else
      predicate =
        Enum.reduce(selected(definition, input), false, fn {_, spec}, acc ->
          condition = matches(schema, spec.source, spec, term)
          dynamic(^condition or ^acc)
        end)

      where(query, ^predicate)
    end
  end

  def filter(_, _, _), do: raise(ArgumentError, "expected an authorized schema-backed Ecto query")

  @weight %{highest: 1.0, high: 0.4, normal: 0.2, low: 0.1}
  @tiers %{
    exact: [exact: 5],
    prefix: [prefix: 4, exact: 5],
    text: [text: 3, prefix: 4, exact: 5],
    contains: [contains: 2, text: 3, prefix: 4, exact: 5],
    fuzzy: [fuzzy: 1]
  }

  @doc """
  Appends relevance and primary-key order to a filtered listing. Use this
  instead of a caller sort, passing the same term and declarations as `filter/3`.
  A field's strongest match wins. Within each tier, weights use PostgreSQL's
  default A, B, C and D coefficients.
  """
  def order_by_relevance(%Ecto.Query{} = query, input, fields) do
    {term, _} = input!(input, fields)
    %{from: %{source: {_, schema}}} = query
    definition = definition!(schema, fields)

    if term == "" do
      query
    else
      [pk] = schema.__schema__(:primary_key)

      score = relevance(definition, input, term)

      order_by(query, ^[desc: score, asc: pk])
    end
  end

  defp selected(definition, %Input{profile: profile}),
    do: Keyword.take(definition.fields, profile.fields)

  defp selected(%{profiles: profiles, fields: fields}, _),
    do: Keyword.take(fields, profiles.listing.fields)

  defp selected(definition, _), do: definition.fields

  @doc "Builds the ranking expression shared by ordering, keyset pagination and result scores."
  def relevance(definition, input, term) do
    Enum.reduce(selected(definition, input), dynamic(0.0), fn {_, spec}, best ->
      rank = rank(definition.schema, spec, term)
      dynamic(fragment("greatest(?, ?)", ^best, ^rank))
    end)
  end

  defp rank(schema, spec, term) do
    tiers = Map.fetch!(@tiers, spec.match)
    tiers = if spec.fuzzy and spec.match != :fuzzy, do: [{:fuzzy, 1} | tiers], else: tiers

    rank =
      Enum.reduce(tiers, dynamic(0.0), fn {strategy, tier}, fallback ->
        condition = matches(schema, spec.source, %{match: strategy, fuzzy: false}, term)
        score = tier + Map.fetch!(@weight, spec.weight)
        dynamic(fragment("CASE WHEN ? THEN ?::float8 ELSE ? END", ^condition, ^score, ^fallback))
      end)

    eligible = matches(schema, spec.source, spec, term)
    dynamic(fragment("CASE WHEN ? THEN ? ELSE 0 END", ^eligible, ^rank))
  end

  defp definition!(schema, fields) when is_list(fields), do: Resource.compile!(schema, fields)

  defp definition!(schema, resource) do
    case resource.__search__() do
      %{schema: ^schema} = definition -> definition
      _ -> raise ArgumentError, "resource does not match query schema"
    end
  end

  defp input!(%Input{resource: resource, term: term, filters: filters}, resource),
    do: {term, filters}

  defp input!(value, _) do
    case Input.text(value) do
      {:ok, term} -> {term, %{}}
      {:error, _} -> raise ArgumentError, "invalid search input"
    end
  end

  defp matches(schema, [association | rest], spec, term) when rest != [] do
    [pk] = schema.__schema__(:primary_key)
    {column, joins} = List.pop_at([association | rest], -1)

    related =
      Enum.reduce(joins, from(r in schema), fn name, query ->
        join(query, :inner, [..., parent], child in assoc(parent, ^name))
      end)

    condition = predicate(dynamic([..., r], field(r, ^column)), spec, term)
    ids = from r in related, where: ^condition, select: field(r, ^pk)
    dynamic([r], field(r, ^pk) in subquery(ids))
  end

  defp matches(_, fun, spec, term) when is_function(fun, 0), do: predicate(fun.(), spec, term)
  defp matches(_, [name], spec, term), do: matches(nil, name, spec, term)
  defp matches(_, name, spec, term), do: predicate(dynamic([r], field(r, ^name)), spec, term)

  defp predicate(column, spec, term) do
    primary = match_field(spec.match, column, term)

    if spec.fuzzy and spec.match != :fuzzy do
      fuzzy = match_field(:fuzzy, column, term)
      dynamic(^primary or ^fuzzy)
    else
      primary
    end
  end

  defp match_field(:text, column, term) do
    dynamic(
      Torus.to_tsquery(^column, ^term,
        language: "simple",
        term_function: :plainto_tsquery,
        empty_return: false
      )
    )
  end

  defp match_field(:exact, column, term),
    do: dynamic(fragment("lower(?) = lower(?::text)", ^column, ^term))

  defp match_field(:fuzzy, column, term),
    do: dynamic(fragment("word_similarity(?::text, ?) >= 0.4", ^term, ^column))

  defp match_field(strategy, column, term) when strategy in [:prefix, :contains] do
    escaped = String.replace(term, ["%", "_", "\\"], &("\\" <> &1))
    pattern = if strategy == :prefix, do: escaped <> "%", else: "%" <> escaped <> "%"
    dynamic(ilike(^column, ^pattern))
  end
end
