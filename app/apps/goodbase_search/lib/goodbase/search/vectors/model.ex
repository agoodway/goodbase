defmodule GoodBase.Search.Vectors.Model do
  @moduledoc false
  import GoodBase.Search.Indexing.Store, only: [query!: 2]

  @doc "Reads application-level model definitions without loading a provider."
  def configured, do: Application.get_env(:goodbase_search, :embedding_models, %{})

  @doc "Validates a model declaration. Providers default to external processing."
  def config(id) do
    opts = configured()[id] || []
    distance = Keyword.get(opts, :distance, :cosine_distance)
    external = Keyword.get(opts, :external, true)
    provider = opts[:provider]

    if name?(id) and name?(opts[:model]) and provider?(provider, opts[:billing]) and
         opts[:dimensions] in 1..16_000 and distance in [:cosine_distance, :l2_distance] and
         cutoff?(opts[:cutoff]) and is_boolean(external) do
      {:ok,
       %{
         id: id,
         model: opts[:model],
         provider: provider,
         dimensions: opts[:dimensions],
         distance: distance,
         cutoff: opts[:cutoff] * 1.0,
         external: external,
         billing: opts[:billing]
       }}
    else
      {:error, :incompatible_model}
    end
  end

  defp name?(value), do: is_binary(value) and value != ""
  defp cutoff?(value), do: is_number(value) and value > 0

  defp provider?(provider, {:spending, paths}) do
    Keyword.keyword?(paths) and paths != [] and
      Keyword.keys(paths) -- [:interactive, :background] == [] and
      is_atom(provider) and Code.ensure_loaded?(provider) and
      function_exported?(provider, :embed_once, 3)
  end

  defp provider?(provider, billing) when billing in [nil, :free] do
    is_atom(provider) and Code.ensure_loaded?(provider) and
      function_exported?(provider, :generate, 2) and
      function_exported?(provider, :embedding_model, 1)
  end

  defp provider?(_, _), do: false

  @doc "The immutable fields stored for each model ID. Cutoffs may change at runtime."
  def signature(m),
    do: [
      m.id,
      Atom.to_string(m.provider),
      m.model,
      m.dimensions,
      Atom.to_string(m.distance),
      m.external
    ]

  @doc "Resolves a stored model only if its state and application signature match."
  def fetch(id, states) do
    with {:ok, m} <- config(id) do
      signature = signature(m)

      case query!(
             """
             SELECT id,provider,model,dimensions,distance,external FROM search_embedding_models
             WHERE id=$1 AND state=ANY($2::text[])
             """,
             [id, states]
           ).rows do
        [^signature] -> {:ok, m}
        [] -> {:error, :invalid_state}
        _ -> {:error, :incompatible_model}
      end
    end
  end

  @doc "Checks provider identity, batch length and dimensions. Usage counts are estimates."
  def generate(%{billing: {:spending, _}}, _, _), do: {:error, :paid_route_required}

  def generate(m, texts, kind) do
    start = System.monotonic_time()
    result = call(m, texts)

    :telemetry.execute(
      [:goodbase, :search, :embedding, :stop],
      %{
        duration: System.monotonic_time() - start,
        inputs: length(texts),
        tokens: Enum.sum_by(texts, &div(byte_size(&1) + 3, 4)),
        failures: if(match?({:ok, _}, result), do: 0, else: 1)
      },
      %{kind: kind, model_id: m.id, token_count_estimated: true}
    )

    result
  end

  defp call(m, texts) do
    opts = [embedding_module: m.provider, model: m.model]

    with true <- m.provider.embedding_model(opts) == m.model,
         vectors when length(vectors) == length(texts) <- Torus.to_vectors(texts, opts),
         true <- Enum.all?(vectors, &valid?(&1, m)) do
      {:ok, vectors}
    else
      _ -> {:error, :incompatible_model}
    end
  rescue
    _ -> {:error, :embedding_provider_unavailable}
  catch
    :exit, _ -> {:error, :embedding_provider_unavailable}
  end

  defp valid?(%Pgvector{} = vector, m) do
    values = Pgvector.to_list(vector)

    length(values) == m.dimensions and
      (m.distance != :cosine_distance or Enum.any?(values, &(&1 != 0)))
  end

  defp valid?(_, _), do: false
end
