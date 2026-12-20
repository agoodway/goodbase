defmodule GoodBase.Search.Request do
  @moduledoc "Validates the whole request before any resource query runs."
  alias GoodBase.Search.{Catalog, Input, Limits}

  @doc "An optional bounded invocation key, scoped to the authenticated principal."
  def valid_retry_key?(key), do: is_nil(key) or (is_binary(key) and byte_size(key) in 1..128)

  @common [:filters, :profile, :consumer]
  @suggest @common ++ [:resource, :limit, :min_chars, :highlight]
  @search @suggest ++ [:resources, :group, :after, :per_group, :mode, :group_by]

  @doc "Resolves targets and applies operation-specific defaults and caps."
  def prepare(operation, scope, term, opts) do
    opts = Keyword.put_new(opts, :profile, default_profile(operation, opts[:consumer]))

    with :ok <- options(operation, opts),
         {:ok, text} <- Input.text(term),
         {:ok, resources, consumer} <- targets(operation, scope, opts),
         {:ok, inputs} <- inputs(resources, text, opts),
         :ok <- compatible(inputs, opts) do
      limit = Keyword.get(opts, :limit, default_limit(operation, inputs))

      {:ok,
       %{
         operation: operation,
         scope: scope,
         inputs: inputs,
         consumer: consumer,
         limit: limit,
         per_group: Keyword.get(opts, :per_group, limit),
         min_chars: opts[:min_chars],
         highlight: Keyword.get(opts, :highlight, true),
         grouped?: length(inputs) > 1
       }}
    end
  end

  defp default_profile(:suggest, _), do: :typeahead
  defp default_profile(:search, :command_palette), do: :command_palette
  defp default_profile(:search, _), do: :listing

  defp default_limit(:suggest, [input]),
    do: min(input.profile.limit || Limits.get(:suggest_default), Limits.get(:suggest_max))

  defp default_limit(:search, _), do: Limits.get(:search_default)

  @doc "Checks resolution access without applying term or suggestion limits."
  def resolution(scope, resource, opts) do
    consumer = Keyword.get(opts, :consumer, :local)

    with {:ok, opts} <- Keyword.validate(opts, @common),
         true <- permitted?(resource, scope, :resolve, consumer),
         {:ok, input} <-
           Input.normalize(resource, nil, Keyword.put_new(opts, :profile, :typeahead)) do
      {:ok, input, consumer}
    else
      false -> {:error, :unavailable}
      {:error, keys} when is_list(keys) -> invalid(:options)
      error -> error
    end
  end

  defp options(operation, opts) do
    keys = if operation == :suggest, do: @suggest, else: @search
    max = if operation == :suggest, do: :suggest_max, else: :search_max

    cond do
      Keyword.keys(opts) -- keys != [] -> invalid(:options)
      Keyword.get(opts, :mode, :direct) != :direct -> invalid(:mode)
      Keyword.get(opts, :group_by, :resource) != :resource -> invalid(:group_by)
      operation == :suggest and not Keyword.has_key?(opts, :resource) -> invalid(:resource)
      true -> bounds(opts, Limits.all(), max)
    end
  end

  defp bounds(opts, limits, max) do
    cond do
      Keyword.get(opts, :limit, 1) not in 1..limits[max]//1 -> invalid(:limit)
      Keyword.get(opts, :per_group, 1) not in 1..limits.search_max//1 -> invalid(:per_group)
      Keyword.get(opts, :min_chars, 1) not in 1..limits.term_max//1 -> invalid(:min_chars)
      not is_boolean(Keyword.get(opts, :highlight, true)) -> invalid(:highlight)
      true -> :ok
    end
  end

  defp targets(operation, scope, opts) do
    case {Keyword.fetch(opts, :resource), Keyword.fetch(opts, :resources)} do
      {:error, :error} ->
        consumer = Keyword.get(opts, :consumer, :global_search)

        resources =
          Enum.filter(
            Catalog.registered(),
            &(operation in Catalog.operations(&1, scope, consumer))
          )

        {:ok, resources, consumer}

      {{:ok, resource}, :error} ->
        explicit([resource], scope, operation, opts)

      {:error, {:ok, [_ | _] = resources}} ->
        explicit(resources, scope, operation, opts)

      _ ->
        invalid(:resources)
    end
  end

  defp explicit(resources, scope, operation, opts) do
    consumer = Keyword.get(opts, :consumer, :local)

    if Enum.all?(resources, &permitted?(&1, scope, operation, consumer)) do
      names = Enum.map(resources, & &1.__search__().name)
      if names == Enum.uniq(names), do: {:ok, resources, consumer}, else: invalid(:resources)
    else
      {:error, :unavailable}
    end
  end

  defp permitted?(resource, scope, operation, :local) do
    is_atom(resource) and Code.ensure_loaded?(resource) and
      function_exported?(resource, :__search__, 0) and resource.available?(scope, operation)
  end

  defp permitted?(resource, scope, operation, consumer) do
    resource in Catalog.registered() and
      operation in Catalog.operations(resource, scope, consumer)
  end

  defp inputs(resources, term, opts) do
    Enum.reduce_while(Enum.reverse(resources), {:ok, []}, fn resource, {:ok, acc} ->
      case Input.from_text(resource, term, opts) do
        {:ok, input} -> {:cont, {:ok, [input | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  defp compatible([], opts) do
    if Keyword.get(opts, :filters, %{}) == %{} and
         opts[:profile] in [
           :listing,
           :typeahead,
           :command_palette,
           "listing",
           "typeahead",
           "command_palette"
         ],
       do: :ok,
       else: invalid(:resources)
  end

  defp compatible(inputs, opts) do
    types =
      Enum.map(inputs, fn input ->
        Map.new(Map.keys(input.filters), &{&1, elem(input.resource.__search__().filters[&1], 0)})
      end)

    cond do
      length(Enum.uniq(types)) > 1 ->
        invalid(:filters)

      length(inputs) == 1 and exceeds_limit?(hd(inputs).profile.limit, opts[:limit]) ->
        invalid(:limit)

      Enum.any?(
        inputs,
        &(opts[:min_chars] != nil and opts[:min_chars] < (&1.profile.min_chars || 1))
      ) ->
        invalid(:min_chars)

      true ->
        :ok
    end
  end

  defp exceeds_limit?(cap, limit), do: is_integer(cap) and is_integer(limit) and limit > cap

  defp invalid(key), do: {:error, {:validation, %{key => :invalid}}}
end
