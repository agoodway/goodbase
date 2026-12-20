defmodule GoodBase.Runtime.Dispatch.Registry do
  @moduledoc """
  Fixed local grants and operation bindings. Only trusted generation startup
  supplies handlers. The contract owns input schemas and output projection.
  """

  alias GoodBase.Runtime.Contract.Features
  alias GoodBase.Runtime.Contract.Request

  @inspection "inspection.v1"
  @options [
    :name,
    :identity,
    :grants,
    :features,
    :inspection,
    :catalog,
    :identify,
    :resolve,
    :component_count
  ]
  @bindings %{
    "overview" => :inspection,
    "health" => :inspection,
    "supervision" => :inspection,
    "processes" => :inspection,
    "process" => :inspection,
    "components" => :catalog,
    "component" => :catalog
  }

  @doc "Bind reviewed P1 verbs once, rejecting incomplete or overlapping registrations."
  def new(options) do
    operations = Request.operations()
    entries = Keyword.get(options, :features, [])

    with {:ok, _} <- Keyword.validate(options, @options),
         true <- is_function(options[:inspection], 3) and is_function(options[:catalog], 3),
         count when is_function(count, 0) <- options[:component_count],
         identify when is_function(identify, 1) <- options[:identify],
         resolve when is_function(resolve, 2) <- options[:resolve],
         {:ok, features} <- Features.bind(entries),
         supported = MapSet.new([@inspection | Enum.map(entries, &elem(&1, 0))]),
         %MapSet{} = grants <- Keyword.get(options, :grants, supported),
         true <- MapSet.subset?(grants, supported),
         true <- Enum.sort(operations) == Enum.sort(Map.keys(@bindings)) do
      handlers =
        Map.new(@bindings, fn {op, key} ->
          {op, Keyword.fetch!(options, key)}
        end)

      {:ok,
       %{
         handlers: Map.put(handlers, "hello", &hello/3),
         features: features,
         operations: operations ++ granted_operations(features, grants),
         capabilities: Features.capabilities(grants),
         grants: grants,
         component_count: count,
         identify: identify,
         resolve: resolve
       }}
    else
      _ -> {:error, :invalid_registry}
    end
  end

  defp granted_operations(features, grants) do
    features
    |> Enum.filter(fn {_, {grant, _}} -> MapSet.member?(grants, grant) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  @doc "Check membership and the generation's current grant at admission and release."
  def authorize(registry, operation) do
    case Map.fetch(registry.features, operation) do
      {:ok, {grant, _}} ->
        if MapSet.member?(registry.grants, grant), do: :ok, else: {:error, :access_denied}

      :error ->
        if Map.has_key?(registry.handlers, operation) and
             MapSet.member?(registry.grants, @inspection),
           do: :ok,
           else: {:error, :access_denied}
    end
  end

  @doc "Invoke a registered handler inside the bounded request worker."
  def run(registry, context, operation, params) do
    context =
      Map.merge(context, %{
        grants: registry.grants,
        identify: registry.identify,
        operations: registry.operations,
        capabilities: registry.capabilities
      })

    ctx =
      Map.merge(context, %{
        resolve: fn id -> registry.resolve.(context, id) end,
        component_count: if(operation != "hello", do: registry.component_count.())
      })

    case Map.fetch(registry.features, operation) do
      {:ok, {_, mod}} -> mod.handle(ctx, operation, params)
      :error -> Map.fetch!(registry.handlers, operation).(ctx, operation, params)
    end
  end

  defp hello(ctx, "hello", %{}) do
    {:ok, %{"started_at" => ctx.identity.started_at, "protocol_versions" => [1]}, []}
  end
end
