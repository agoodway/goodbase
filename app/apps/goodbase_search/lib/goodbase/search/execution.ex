defmodule GoodBase.Search.Execution do
  @moduledoc "Executes validated requests against current scoped Ecto queries."
  import Ecto.Query
  alias GoodBase.{Repo, Search}
  alias GoodBase.Search.{Limits, Page, Request, Response, Result}

  @doc "Runs a bounded search or suggestion request."
  def run(operation, scope, term, opts) do
    with {:ok, request} <- Request.prepare(operation, scope, term, opts),
         {:ok, inputs, position} <- Page.resume(request, opts) do
      pages = dispatch(inputs, fn input -> fetch(request, input, position) end)
      Page.assemble(request, pages, position)
    end
  end

  @doc "Casts IDs to the source primary key type, rechecks visibility and restores caller order."
  def resolve(scope, resource, ids, opts) do
    with {:ok, input, consumer} <- Request.resolution(scope, resource, opts),
         definition = resource.__search__(),
         {:ok, ids} <- cast_ids(definition, List.wrap(ids), Limits.get(:resolve_max)) do
      [{_, result}] = dispatch([input], &lookup(scope, &1, ids, consumer))

      result
    end
  end

  defp lookup(scope, input, ids, consumer) do
    with {:ok, query} <- source(scope, input) do
      pk = input.resource.__search__().pk

      rows =
        query
        |> where([r], field(r, ^pk) in ^ids)
        |> select([r], %{record: r, score: nil})
        |> Repo.all(log: false)

      hits = Result.present(rows, input.resource, consumer, "") |> Map.new(&{&1.id, &1})
      ordered = for id <- ids, hit = hits[to_string(id)], do: hit
      {:ok, %Response{results: ordered}}
    end
  end

  defp cast_ids(definition, ids, max) when length(ids) <= max do
    type = definition.schema.__schema__(:type, definition.pk)
    cast = Enum.map(ids, &cast_id(type, &1))
    values = for {:ok, value} <- cast, not is_nil(value), do: value

    if length(ids) == length(values),
      do: {:ok, values},
      else: {:error, {:validation, %{ids: :invalid}}}
  end

  defp cast_ids(_, _, _), do: {:error, {:validation, %{ids: :too_many}}}

  defp cast_id(type, id) when type in [:binary_id, Ecto.UUID] do
    if is_binary(id) and byte_size(id) == 36, do: Ecto.UUID.cast(id), else: :error
  end

  defp cast_id(type, id), do: Ecto.Type.cast(type, id)

  defp dispatch(inputs, fun) do
    if Repo.in_transaction?() do
      Enum.map(inputs, fn input -> {input.resource.__search__(), fun.(input)} end)
    else
      parallel(inputs, fun)
    end
  end

  defp parallel(inputs, fun) do
    tasks =
      Task.Supervisor.async_stream_nolink(GoodBase.Search.Tasks, inputs, fun,
        timeout: Application.get_env(:goodbase_search, :timeout, 5000),
        on_timeout: :kill_task,
        max_concurrency: 4
      )

    Enum.zip_with(inputs, tasks, fn input, outcome ->
      {input.resource.__search__(), outcome(outcome)}
    end)
  end

  defp outcome({:ok, result}), do: result
  defp outcome({:exit, :timeout}), do: {:error, :timeout}
  defp outcome({:exit, _}), do: {:error, :resource_failed}

  defp fetch(request, input, position) do
    profile = input.profile

    minimum =
      request.min_chars || profile.min_chars || if(profile.name == :listing, do: 1, else: 2)

    ceiling = profile.limit || if(profile.name == :command_palette, do: 8, else: request.limit)
    cap = Enum.min([ceiling, request.limit, request.per_group])

    with true <- length(String.codepoints(input.term)) >= minimum,
         {:ok, query} <- source(request.scope, input) do
      rows = ranked(query, input, position, cap)
      term = if request.highlight, do: input.term, else: ""
      {:ok, Result.present(rows, input.resource, request.consumer, term), cap}
    else
      false -> {:ok, [], cap}
      error -> error
    end
  end

  defp source(scope, input) do
    query = Search.query(scope, input.resource, input)

    if query.limit || query.offset || not full_record?(query.select),
      do: {:error, :resource_failed},
      else: {:ok, exclude(query, :select)}
  end

  defp full_record?(nil), do: true
  defp full_record?(%{expr: {:&, _, [0]}, take: take}), do: map_size(take) == 0
  defp full_record?(_), do: false

  defp ranked(query, input, position, cap) do
    definition = input.resource.__search__()
    score = Search.relevance(definition, input, input.term)
    {query, score} = ranking_source(query, score, definition.pk)

    query
    |> seek(position, score, definition.pk)
    |> select([r], %{record: r})
    |> select_merge(^%{score: score})
    |> order_by(^[desc: score, asc: definition.pk])
    |> limit(^(cap + 1))
    |> Repo.all(log: false)
  end

  defp ranking_source(%{distinct: nil} = query, score, _pk),
    do: {exclude(query, :order_by), score}

  defp ranking_source(%{distinct: %{expr: true}} = query, score, pk) do
    query
    |> exclude(:distinct)
    |> exclude(:order_by)
    |> distinct([r], field(r, ^pk))
    |> order_by(^[desc: score])
    |> ranking_source(score, pk)
  end

  defp ranking_source(query, score, pk) do
    # DISTINCT ON forces its keys ahead of relevance. Seek only after choosing each row.
    ranked =
      query
      |> select([r], %{id: field(r, ^pk)})
      |> select_merge(^%{score: score})

    root = %Ecto.Query{from: query.from, prefix: query.prefix}
    joined = join(root, :inner, [r], hit in subquery(ranked), on: field(r, ^pk) == hit.id)
    {joined, dynamic([_, hit], hit.score)}
  end

  defp seek(query, nil, _, _), do: query

  defp seek(query, {rank, id}, score, pk) do
    condition = dynamic([r], ^score < ^rank or (^score == ^rank and field(r, ^pk) > ^id))
    where(query, ^condition)
  end
end
