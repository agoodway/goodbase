defmodule GoodBase.Search.Resource do
  @moduledoc """
  Declares searchable fields on a product-owned, scoped Ecto query.

      defmodule MyApp.Search.Customers do
        use GoodBase.Search.Resource, schema: MyApp.Customer

        field :name, weight: :high, fuzzy: true
        field :reference, match: :exact
        field :company_name, source: [:company, :name]
        filter :status, :enum, values: [:active, :inactive]

        def query(scope), do: MyApp.Customers.visible_to(scope)
      end

  Declare only fields and related data the caller may search. A field can also
  use an exported zero-arity function returning an Ecto dynamic expression as
  its `:source`. The product supplies any named joins used by the expression.
  """

  alias GoodBase.Search.{Definition, IndexSpec}

  @callback query(term()) :: Ecto.Queryable.t()
  @callback available?(
              term(),
              :search | :suggest | :resolve | :retrieve | :similar | :get_document | :get_passage
            ) :: boolean()

  @doc "Installs the field and filter declarations and requires an explicit query/1."
  defmacro __using__(opts) do
    quote do
      @behaviour GoodBase.Search.Resource
      import GoodBase.Search.Resource,
        only: [
          field: 1,
          field: 2,
          filter: 2,
          filter: 3,
          profile: 2,
          display: 1,
          expose: 1,
          metadata: 2,
          metadata: 3,
          index: 1
        ]

      Module.register_attribute(__MODULE__, :search_fields, accumulate: true)
      Module.register_attribute(__MODULE__, :search_filters, accumulate: true)
      Module.register_attribute(__MODULE__, :search_profiles, accumulate: true)
      Module.register_attribute(__MODULE__, :search_metadata, accumulate: true)
      @search_options unquote(Keyword.validate!(opts, [:schema, :name, :label]))
      @search_display []
      @search_exposure []
      @search_index nil
      @doc "Whether this scope may use the operation, independently of row visibility."
      def available?(_scope, _operation), do: true
      defoverridable available?: 2
      @before_compile GoodBase.Search.Resource
    end
  end

  @doc "Declares a text field, its matching strategy and optional source."
  defmacro field(name, opts \\ []) do
    quote do: @search_fields({unquote(name), unquote(opts)})
  end

  @doc "Declares an equality filter. Enum values must be an explicit list of atoms."
  defmacro filter(name, type, opts \\ []) do
    quote do: @search_filters({unquote(name), unquote(type), unquote(opts)})
  end

  @doc "Narrows searchable fields and sets interaction bounds."
  defmacro profile(name, do: block) do
    opts = entries!(block, [:fields, :limit, :min_chars])
    quote do: @search_profiles({unquote(name), unquote(opts)})
  end

  @doc "Declares presentation fields or unary functions on a source record."
  defmacro display(do: block) do
    entries = entries!(block, [:title, :subtitle, :description, :icon, :image, :badge, :path])
    quote do: @search_display(unquote(Macro.escape(entries)))
  end

  @doc "Grants operations to named consumers. Omitted consumers have no access."
  defmacro expose(do: block) do
    opts = entries!(block, [:global_search, :command_palette, :api, :support, :mcp])
    quote do: @search_exposure(unquote(opts))
  end

  @doc """
  Opts the resource into managed keyword indexing. Direct search stays the
  default; `mode: :indexed` searches the index. See `GoodBase.Search.IndexSpec`.
  """
  defmacro index(do: block) do
    {entries, functions} = IndexSpec.parse!(block, __CALLER__)
    quote do: @search_index({unquote(Macro.escape(entries)), unquote(Macro.escape(functions))})
  end

  @doc "Declares a typed result value, optionally computed by a unary function."
  defmacro metadata(name, type, opts \\ []) do
    opts = Keyword.validate!(opts, [:source, :nullable])
    source = Keyword.get(opts, :source, name)

    quote do:
            @search_metadata(
              {unquote(name), unquote(type), unquote(Keyword.get(opts, :nullable, false)),
               unquote(Macro.escape(source))}
            )
  end

  defp entries!(block, allowed) do
    statements =
      case block do
        {:__block__, _, statements} -> statements
        statement -> [statement]
      end

    entries =
      Enum.map(statements, fn
        {key, _, [value]} -> {key, value}
        other -> raise ArgumentError, "invalid declaration #{Macro.to_string(other)}"
      end)

    unique!(entries)
    Keyword.validate!(entries, allowed)
  end

  @doc false
  defmacro __before_compile__(env) do
    module = env.module
    opts = Module.get_attribute(module, :search_options)
    schema = Keyword.fetch!(opts, :schema)
    fields = Module.get_attribute(module, :search_fields) |> Enum.reverse()
    filters = Module.get_attribute(module, :search_filters)

    unless Module.defines?(module, {:query, 1}, :def),
      do: raise(ArgumentError, "must define a scoped query/1")

    base = compile!(schema, fields, filters)
    {definition, display, metadata} = Definition.build!(module, opts, base)

    {index, functions} =
      case Module.get_attribute(module, :search_index) do
        nil ->
          {nil, %{}}

        {entries, functions} ->
          raw = Module.get_attribute(module, :search_display)
          {IndexSpec.build!(entries, base, raw, functions), functions}
      end

    definition = Map.put(definition, :index, index)

    quote do
      @doc "Returns the compiled search fields, filters and optional index settings."
      def __search__, do: unquote(Macro.escape(definition))

      @doc false
      def __index__, do: unquote({:%{}, [], Map.to_list(functions)})

      @doc "Returns field and function sources used to present a result."
      def __presentation__, do: {unquote(display), unquote(metadata)}
    end
  rescue
    error in ArgumentError ->
      reraise ArgumentError, [message: "#{inspect(env.module)}: #{error.message}"], __STACKTRACE__
  end

  @doc "Validates resource declarations and runtime field shorthand against an Ecto schema."
  def compile!(schema, fields, filters \\ []) do
    Code.ensure_compiled!(schema)
    if fields == [], do: raise(ArgumentError, "expected at least one searchable field")
    fields = Enum.map(fields, &field!(schema, &1))
    filters = Enum.map(filters, &filter!(schema, &1))
    unique!(fields)
    unique!(filters)
    %{schema: schema, fields: fields, filters: filters}
  end

  defp unique!(items) do
    if length(Enum.uniq_by(items, &elem(&1, 0))) != length(items),
      do: raise(ArgumentError, "duplicate declaration in #{inspect(items)}")
  end

  defp field!(schema, name) when is_atom(name), do: field!(schema, {name, []})

  defp field!(schema, {name, opts}) when is_atom(name) do
    opts = Keyword.validate!(opts, source: name, match: :text, fuzzy: false, weight: :normal)

    unless opts[:match] in [:text, :prefix, :exact, :contains, :fuzzy] and
             opts[:weight] in [:highest, :high, :normal, :low] and is_boolean(opts[:fuzzy]),
           do: raise(ArgumentError, "invalid search options for #{inspect(name)}")

    source = opts[:source]
    unless is_function(source, 0), do: validate_path!(schema, List.wrap(source))
    {name, Map.new(opts)}
  end

  defp field!(_, field), do: raise(ArgumentError, "invalid search field #{inspect(field)}")

  defp validate_path!(schema, [name]) do
    unless name in schema.__schema__(:fields) and
             Ecto.Type.type(schema.__schema__(:type, name)) == :string,
           do:
             raise(ArgumentError, "expected a text field #{inspect(name)} on #{inspect(schema)}")
  end

  defp validate_path!(schema, [name | rest]) do
    case schema.__schema__(:association, name) do
      %{related: related} -> validate_path!(related, rest)
      _ -> raise ArgumentError, "unknown association #{inspect(name)} on #{inspect(schema)}"
    end
  end

  defp validate_path!(_, []), do: raise(ArgumentError, "empty source path")

  defp filter!(schema, {name, type, opts}) do
    opts = Keyword.validate!(opts, [:values])
    values = opts[:values]

    unless name in schema.__schema__(:fields) and valid_type?(type, values),
      do: raise(ArgumentError, "invalid #{inspect(type)} filter #{inspect(name)}")

    {name, {type, values}}
  end

  defp valid_type?(:enum, [_ | _] = values), do: Enum.all?(values, &is_atom/1)
  defp valid_type?(type, nil), do: type in [:string, :uuid, :date, :boolean, :integer]
  defp valid_type?(_, _), do: false
end
