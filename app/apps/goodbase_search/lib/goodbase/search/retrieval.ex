defmodule GoodBase.Search.Retrieval do
  @moduledoc """
  Resolves the entire request before ranking. Indexed owns live visibility,
  Vectors owns the final local/external embedding decision. Neither operation
  grants permission to send passages to a reranker or a hosted model.
  """
  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Search.{Catalog, Context, Indexed, Passages, Request, Vectors}
  alias GoodBase.Search.Indexing.Target
  alias GoodBase.Search.Vectors.Paid

  @common [:retry_key, :resource, :filters, :consumer, :limit, :strategy, :hosted]
  @context [
    :resources,
    :max_tokens,
    :count_mode,
    :tokenizer,
    :format,
    :surrounding_chunks,
    :max_per_document,
    :reranker
  ]

  @doc "Ranks, expands and packs authorized source material."
  def retrieve(scope, question, opts) do
    with :ok <- validate(opts, :retrieve),
         {:ok, text, inputs} <- prepare(scope, question, :retrieve, opts),
         {:ok, budget} <- Context.budget(opts),
         {:ok, rows, info, fresh} <- rank(scope, text, inputs, opts),
         rows = Passages.select(fresh, inputs, rows, opts),
         {rows, info} = rerank(text, inputs, rows, info, opts),
         {:ok, packed} <- Context.pack(rows, budget) do
      {:ok, Map.merge(info, packed)}
    end
  end

  @doc "Resolves a seed by identity, never trusting caller-supplied record text."
  def similar(scope, seed, opts) do
    with :ok <- validate(opts, :similar),
         {:ok, resource, value} <- seed_resource(seed, opts[:resource]),
         opts = Keyword.put(opts, :resource, resource),
         {:ok, text, [{target, input}] = inputs} <-
           prepare(scope, seed_text(value), :similar, opts),
         {:ok, text, excluded} <- seed_query(scope, inputs, text, value),
         candidates = [{%{target | excluded_source_id: excluded}, input}],
         {:ok, rows, info, fresh} <- rank(scope, text, candidates, opts) do
      results =
        rows
        |> Enum.uniq_by(& &1.id)
        |> Enum.take(Keyword.get(opts, :limit, 5))
        |> Passages.records(fresh, inputs)

      {:ok, Map.put(info, :data, results)}
    end
  end

  defp seed_resource(%schema{} = record, resource) do
    candidates = if resource, do: List.wrap(Target.new(resource)), else: Target.registered()

    case Enum.filter(candidates, &(&1.schema == schema and &1.retrieval)) do
      [target] -> {:ok, target.module, {:id, to_string(Map.fetch!(record, target.pk))}}
      _ -> invalid(:resource)
    end
  end

  defp seed_resource(seed, resource)
       when is_atom(resource) and not is_nil(resource) and is_binary(seed),
       do: {:ok, resource, seed}

  defp seed_resource({:id, id} = seed, resource)
       when is_atom(resource) and not is_nil(resource) and is_binary(id),
       do: {:ok, resource, seed}

  defp seed_resource(_, _), do: invalid(:resource)
  defp seed_text({:id, _}), do: ""
  defp seed_text(text), do: text

  defp seed_query(scope, inputs, _, {:id, id}), do: Passages.seed(scope, inputs, id)

  defp seed_query(_, _, text, _), do: {:ok, text, nil}

  @doc "Reads only the retrievable content, never the human search index."
  def document(scope, resource, id, opts) do
    with {:ok, _, inputs} <-
           prepare(scope, "", :get_document, Keyword.put(opts, :resource, resource)) do
      Passages.read(scope, inputs, id, nil)
    end
  end

  @doc "Reauthorizes a versioned citation and reads adjacent positions in that version only."
  def expand(
        scope,
        %{resource: key, source_id: id, version: version, position: position} = citation,
        opts
      )
      when is_integer(version) and is_integer(position) do
    resource =
      opts[:resource] ||
        Enum.find_value(Target.registered(), &(&1.key == to_string(key) && &1.module))

    radius = Keyword.get(opts, :surrounding_chunks, 0)

    with true <- radius in 0..30 and citation[:id] == Passages.id(version, position),
         %Target{} = target <- Target.new(resource),
         true <- target.key == to_string(key),
         {:ok, _, inputs} <-
           prepare(scope, "", :get_passage, Keyword.put(opts, :resource, resource)) do
      Passages.read(scope, inputs, id, {version, position, radius})
    else
      _ -> {:error, :unavailable}
    end
  end

  def expand(_, _, _), do: {:error, :unavailable}

  defp validate(opts, :retrieve), do: validate(opts, @common ++ @context, 30)
  defp validate(opts, :similar), do: validate(opts, @common, 25)

  defp validate(opts, allowed, max) do
    if Keyword.keyword?(opts) and Keyword.keys(opts) -- allowed == [],
      do: validate_values(opts, max),
      else: invalid(:options)
  end

  defp validate_values(opts, max) do
    cond do
      not Request.valid_retry_key?(opts[:retry_key]) ->
        invalid(:retry_key)

      Keyword.get(opts, :limit, 1) not in 1..max ->
        invalid(:limit)

      Keyword.get(opts, :max_per_document, 3) not in 1..30 ->
        invalid(:max_per_document)

      Keyword.get(opts, :surrounding_chunks, 0) not in 0..30 ->
        invalid(:surrounding_chunks)

      Keyword.get(opts, :strategy, :keyword) not in [:keyword, :auto, :hybrid, :semantic] ->
        invalid(:strategy)

      not is_nil(opts[:reranker]) and not is_function(opts[:reranker], 2) ->
        invalid(:reranker)

      true ->
        :ok
    end
  end

  defp prepare(scope, question, operation, opts) do
    consumer = Keyword.get(opts, :consumer, :local)
    local = Keyword.take(opts, [:resource, :resources, :filters])

    with {:ok, local} <- authorize(scope, operation, consumer, local),
         {:ok, text, inputs} <- Indexed.prepare(scope, question, local),
         :ok <- approved_content(scope, inputs, operation) do
      if (opts[:hosted] || consumer in [:mcp, :support]) && not granted?(inputs, :hosted_llm),
        do: {:error, :hosted_llm_denied},
        else: {:ok, text, inputs}
    end
  end

  defp approved_content(scope, inputs, operation) do
    if Enum.all?(inputs, fn {target, _} ->
         target.kind == :collection or
           (Catalog.retrievable?(target.module) and
              (operation == :retrieve or target.module.available?(scope, operation)))
       end), do: :ok, else: {:error, :unavailable}
  end

  defp authorize(_, _, :local, opts), do: {:ok, opts}

  defp authorize(scope, operation, consumer, opts) when consumer in [:api, :mcp, :support] do
    allowed =
      Enum.filter(Catalog.registered(), &(operation in Catalog.operations(&1, scope, consumer)))

    requested =
      Keyword.get(opts, :resources, Keyword.get(opts, :resource, allowed)) |> List.wrap()

    if requested != [] and Enum.all?(requested, &(&1 in allowed)) and
         not (Keyword.has_key?(opts, :resources) and Keyword.has_key?(opts, :resource)),
       do: {:ok, [resources: requested] ++ Keyword.take(opts, [:filters])},
       else: {:error, :unavailable}
  end

  defp authorize(_, _, _, _), do: {:error, :unavailable}

  defp granted?(inputs, grant) do
    Enum.all?(inputs, fn {target, _} -> Catalog.granted?(target.module, grant) end)
  end

  defp rank(scope, text, inputs, opts) do
    strategy = Keyword.get(opts, :strategy, :keyword)

    cond do
      text == "" or inputs == [] -> {:ok, [], info(:keyword, nil), scope}
      strategy == :keyword -> keyword(scope, text, inputs, nil)
      true -> vectors(scope, text, inputs, strategy, opts[:retry_key])
    end
  end

  defp vectors(scope, text, inputs, strategy, retry_key) do
    actual = if strategy == :auto, do: :hybrid, else: strategy

    case Vectors.retrieve_scoped(scope, inputs, text, actual, 30, retry_key) do
      {:ok, rows, coverage, fresh} -> {:ok, rows, info(actual, coverage), fresh}
      {:error, :disabled} when strategy == :auto -> keyword(scope, text, inputs, nil)
      {:error, reason} when strategy != :semantic -> fallback(scope, text, inputs, reason)
      {:error, _} = error -> error
    end
  end

  defp fallback(scope, text, inputs, reason) do
    with {:ok, fresh} <- refresh(scope),
         true <- Paid.allowed?(fresh, inputs, [text]) do
      keyword(fresh, text, inputs, reason)
    else
      _ -> {:error, :unavailable}
    end
  end

  defp refresh(%Scope{account: %{}, account_user: %{}} = scope),
    do: Authorization.load_scope(scope, scope.account)

  defp refresh(scope), do: {:ok, scope}

  defp keyword(scope, text, inputs, warning),
    do: {:ok, Indexed.keyword(scope, inputs, text, 30), warn(info(:keyword, nil), warning), scope}

  defp info(strategy, coverage) do
    info = %{strategy: strategy, coverage: coverage, partial: false, warnings: []}

    if coverage && coverage.embedded < coverage.total,
      do: warn(info, :incomplete_coverage),
      else: info
  end

  defp warn(info, nil), do: info

  defp warn(info, reason),
    do: %{info | warnings: info.warnings ++ [%{reason: reason}], partial: true}

  defp rerank(text, inputs, rows, info, opts) do
    cond do
      is_nil(opts[:reranker]) or rows == [] ->
        {rows, info}

      not granted?(inputs, :external_rerank) ->
        {rows, warn(info, :external_rerank_denied)}

      info.strategy == :keyword ->
        {rows, warn(info, :reranking_skipped)}

      true ->
        reorder(opts[:reranker].(text, rows), rows, info)
    end
  end

  defp reorder(result, rows, info) do
    by_id = Map.new(rows, &{&1.id, &1})

    with {:ok, order} when is_list(order) <- result,
         true <- Enum.sort(order) == Enum.sort(Map.keys(by_id)) do
      {Enum.map(order, &Map.fetch!(by_id, &1)), info}
    else
      _ -> {rows, warn(info, :reranker_unavailable)}
    end
  end

  defp invalid(key), do: {:error, {:validation, %{key => :invalid}}}
end
