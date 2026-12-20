defmodule GoodBase.Search.Evaluation do
  @moduledoc """
  Scores a fixed, application-owned set of retrieval judgments. Source IDs are
  strings; use the public passage ID with an explicit strategy, or
  `{source_id, version, position}` for legacy keyword rows. Reports contain
  case numbers, never questions, passage bodies, scope structs or exceptions.
  """
  import Ecto.Query
  alias GoodBase.{Repo, Search}
  alias GoodBase.Search.Indexed
  alias GoodBase.Search.Indexing.Target

  @doc "Runs one strategy and scoring unit. Non-keyword runs require explicit approval."
  def run(scope, opts) do
    target = Target.new(opts[:resource])
    k = opts[:k]
    unit = opts[:unit]
    limit = Keyword.get(opts, :candidate_limit, 30)
    strategy = Keyword.get(opts, :strategy, :keyword)

    cond do
      !match?(%Target{retrieval: true}, target) ->
        {:error, :invalid_resource}

      not valid_limit?(k, limit) ->
        {:error, :invalid_limit}

      unit not in [:source, :passage] ->
        {:error, :invalid_unit}

      strategy not in [:keyword, :semantic, :hybrid] ->
        {:error, :invalid_strategy}

      not approved?(strategy, opts) ->
        {:error, :approval_required}

      !valid_cases?(opts[:cases], judgment_unit(unit, opts[:strategy])) ->
        {:error, :invalid_cases}

      true ->
        evaluate(scope, target, opts, strategy, limit)
    end
  end

  defp valid_limit?(k, limit), do: k in 1..30 and limit in 1..30 and k <= limit
  defp approved?(strategy, opts), do: strategy == :keyword or opts[:approve_external] == true
  defp judgment_unit(:passage, nil), do: :legacy
  defp judgment_unit(unit, _), do: unit

  defp valid_cases?([_ | _] = cases, unit) do
    Enum.all?(cases, fn
      %{query: q, expected: ids} when is_binary(q) and is_list(ids) ->
        String.trim(q) != "" and Enum.all?(ids, &valid_id?(&1, unit))

      _ ->
        false
    end)
  end

  defp valid_cases?(_, _), do: false
  defp valid_id?(id, unit) when unit in [:source, :passage], do: is_binary(id) and id != ""

  defp valid_id?({id, v, p}, :legacy),
    do: valid_id?(id, :source) and is_integer(v) and v > 0 and is_integer(p) and p >= 0

  defp valid_id?(_, _), do: false

  defp evaluate(scope, target, opts, strategy, limit) do
    request = [resource: target.module, limit: limit]

    request =
      if opts[:strategy],
        do:
          request ++
            [
              strategy: strategy,
              count_mode: :estimated,
              max_tokens: Keyword.get(opts, :max_tokens, 4000)
            ],
        else: request

    config = %{
      resource: target.key,
      definition_version: target.definition_version,
      chunker: chunker_config(target.chunk_by),
      corpus_version: opts[:corpus_version],
      scope_version: opts[:scope_version],
      strategy: strategy,
      model: opts[:model],
      cutoff: opts[:cutoff],
      candidate_limit: limit,
      k: opts[:k],
      unit: opts[:unit],
      max_tokens: request[:max_tokens]
    }

    {results, usage} =
      measure_usage(fn ->
        Enum.with_index(opts[:cases], fn example, n ->
          {us, response} = :timer.tc(Search, :retrieve, [scope, example.query, request])
          result = score(response, scope, target, example, config)

          Map.merge(result, %{
            case_number: n + 1,
            latency_us: us,
            positive: example.expected != []
          })
        end)
      end)

    report = %{config: config, cases: results, metrics: summarize(results), usage: usage}

    cond do
      Enum.any?(results, &(&1.status == :unauthorized)) -> {:error, {:unauthorized, report}}
      Enum.any?(results, &(&1.status == :error)) -> {:error, {:retrieval_failed, report}}
      true -> {:ok, Map.put(report, :degraded, Enum.any?(results, & &1.degraded))}
    end
  end

  defp chunker_config({mode, opts}) do
    options = if Keyword.keyword?(opts), do: Map.new(opts), else: opts

    case Jason.encode(options) do
      {:ok, _} -> %{mode: mode, options: options}
      {:error, _} -> %{mode: mode, options: inspect(opts)}
    end
  end

  defp chunker_config(mode), do: mode

  @empty_usage %{calls: 0, tokens: 0, cost: nil, token_count_estimated: false}
  defp measure_usage(fun) do
    ref = make_ref()
    event = [:goodbase, :search, :embedding, :stop]
    :ok = :telemetry.attach(ref, event, &__MODULE__.record_usage/4, {self(), ref})

    try do
      {fun.(), Process.get(ref, @empty_usage)}
    after
      :telemetry.detach(ref)
      Process.delete(ref)
    end
  end

  @doc false
  def record_usage(_, %{tokens: tokens}, %{kind: :query} = meta, {owner, ref})
      when owner == self() do
    usage = Process.get(ref, @empty_usage)

    Process.put(ref, %{
      usage
      | calls: usage.calls + 1,
        tokens: usage.tokens + tokens,
        token_count_estimated: usage.token_count_estimated or meta[:token_count_estimated] == true
    })
  end

  def record_usage(_, _, _, _), do: :ok

  defp score({:error, _}, _, _, _, _), do: %{status: :error}

  defp score({:ok, rows}, scope, target, example, config) when is_list(rows),
    do: score({:ok, %{data: rows, strategy: :keyword}}, scope, target, example, config)

  defp score({:ok, response}, scope, target, example, config) do
    if authorized?(scope, target, response.data) and allowed?(example, response.data) do
      ranked =
        response.data
        |> Enum.map(&identity(&1, config.unit))
        |> Enum.uniq()
        |> Enum.take(config.k)

      expected = MapSet.new(example.expected)
      hits = Enum.count(ranked, &MapSet.member?(expected, &1))
      first = Enum.find_index(ranked, &MapSet.member?(expected, &1))

      %{
        status: :ok,
        strategy: response.strategy,
        degraded:
          response.strategy != config.strategy or Map.get(response, :partial, false) or
            Map.get(response, :warnings, []) != [],
        warnings: Enum.map(Map.get(response, :warnings, []), & &1.reason),
        coverage: response[:coverage],
        context_tokens: response[:token_count],
        context_utilization: ratio(response[:token_count], config.max_tokens),
        estimated: response[:token_count_estimated],
        empty: ranked == [],
        recall: ratio(hits, MapSet.size(expected)),
        precision: hits / config.k,
        reciprocal_rank: if(first, do: 1 / (first + 1), else: 0.0)
      }
    else
      %{status: :unauthorized}
    end
  end

  defp identity(%{source_id: id}, :source), do: id
  defp identity(%{source_id: _, id: id}, :passage), do: id
  defp identity(row, :source), do: row.id
  defp identity(row, :passage), do: {row.id, row.version, row.position}

  defp allowed?(%{denied: ids}, rows), do: Enum.all?(rows, &(identity(&1, :source) not in ids))
  defp allowed?(_, _), do: true

  defp authorized?(_, _, []), do: true

  defp authorized?(scope, target, rows) do
    input = if target.kind == :resource, do: elem(Search.normalize(target.module, ""), 1)
    versions = Enum.map(rows, & &1.version)

    visible =
      from(c in subquery(Indexed.authorized_chunks(scope, [{target, input}])),
        where: c.version_id in ^versions,
        select: {c.resource, c.id, c.version_id, c.position}
      )
      |> Repo.all(log: false)
      |> MapSet.new()

    permitted?(scope, target) and
      Enum.all?(
        rows,
        &MapSet.member?(
          visible,
          {to_string(&1.resource), identity(&1, :source), &1.version, &1.position}
        )
      )
  end

  defp permitted?(scope, %{kind: :resource, module: module}),
    do: module.available?(scope, :retrieve)

  defp permitted?(scope, target), do: target.module.authorized?(scope)

  defp summarize(results) do
    {positive, negative} = Enum.split_with(results, & &1.positive)
    count = length(positive)
    contexts = Enum.filter(results, &is_number(&1[:context_utilization]))

    %{
      positives: count,
      negatives: length(negative),
      recall: mean(positive, :recall),
      precision: mean(positive, :precision),
      mrr: mean(positive, :reciprocal_rank),
      positive_misses: Enum.count(positive, &(&1[:recall] in [nil, 0.0])),
      empty_result_rate: ratio(Enum.count(negative, &(&1[:empty] == true)), length(negative)),
      false_positives: Enum.count(negative, &(&1[:empty] == false)),
      errors: Enum.count(results, &(&1.status != :ok)),
      mean_context_utilization: mean(contexts, :context_utilization),
      mean_latency_us: mean(results, :latency_us)
    }
  end

  defp mean(rows, field), do: ratio(Enum.sum_by(rows, &(&1[field] || 0)), length(rows))
  defp ratio(_, d) when d in [nil, 0], do: nil
  defp ratio(n, d), do: n / d
end
