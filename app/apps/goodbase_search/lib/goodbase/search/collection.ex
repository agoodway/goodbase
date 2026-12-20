defmodule GoodBase.Search.Collection do
  @moduledoc """
  Declares durable, account-scoped documents indexed without an Ecto schema.

      defmodule MyApp.Search.Documentation do
        use GoodBase.Search.Collection, name: :documentation

        retrieval do
          chunk_by :markdown
          strategy :keyword
        end

        expose do
          global_search true
        end

        metadata [:url, :language]

        def authorized?(scope), do: MyApp.Accounts.can_read_docs?(scope)
        def can_write?(scope, action), do: MyApp.Accounts.can_manage_docs?(scope, action)
      end

  Originals live in `search_collection_originals` and are the source of truth;
  the index can always be rebuilt from them. Both callbacks deny by default.
  Register discoverable collections with `config :goodbase_search, collections: [...]`.
  """

  alias GoodBase.Search.Indexing.Chunker

  @callback authorized?(term()) :: boolean()
  @callback can_write?(term(), :create | :replace | :delete) :: boolean()

  @doc "Installs the declarations and default-deny callbacks."
  defmacro __using__(opts) do
    opts = Keyword.validate!(opts, [:name, :label, sync: :async, freshness: :strict])

    quote do
      @behaviour GoodBase.Search.Collection
      import GoodBase.Search.Collection, only: [retrieval: 1, expose: 1, metadata: 1]
      @collection_options unquote(opts)
      @collection_retrieval nil
      @collection_exposure []
      @collection_metadata []

      @doc "Whether the scope may read this collection in its own account."
      def authorized?(_scope), do: false

      @doc "Whether the scope may create, replace or delete documents in its own account."
      def can_write?(_scope, _action), do: false

      defoverridable authorized?: 1, can_write?: 2
      @before_compile GoodBase.Search.Collection
    end
  end

  @doc "Enables passage retrieval with optional chunking, embeddings and external consent."
  defmacro retrieval(do: block) do
    entries = entries!(block)
    quote do: @collection_retrieval(unquote(entries))
  end

  @doc "Grants `global_search` and `command_palette` discovery."
  defmacro expose(do: block) do
    entries = entries!(block)
    quote do: @collection_exposure(unquote(entries))
  end

  @doc "Approves stored metadata keys for results and passages."
  defmacro metadata(keys) do
    quote do: @collection_metadata(unquote(keys))
  end

  defp entries!(block) do
    statements =
      case block do
        {:__block__, _, statements} -> statements
        statement -> [statement]
      end

    Enum.map(statements, fn
      {:chunk_by, _, [mode, opts]} -> {:chunk_by, {mode, opts}}
      {key, _, [value]} when is_atom(key) -> {key, value}
      other -> raise ArgumentError, "invalid declaration #{Macro.to_string(other)}"
    end)
  end

  @doc "Compiles and validates the collection's settings."
  defmacro __before_compile__(env) do
    definition = definition!(env.module)

    quote do
      @doc "Returns the compiled collection settings."
      def __collection__, do: unquote(Macro.escape(definition))
    end
  end

  @doc "Validates the accumulated declarations of a collection module."
  def definition!(module) do
    opts = Module.get_attribute(module, :collection_options)
    name = Keyword.fetch!(opts, :name)
    retrieval = retrieval!(Module.get_attribute(module, :collection_retrieval))
    metadata = Module.get_attribute(module, :collection_metadata)

    exposure =
      Keyword.validate!(Module.get_attribute(module, :collection_exposure), [
        :global_search,
        :command_palette
      ])

    unless is_atom(name) and name not in [nil, true, false] and is_list(metadata) and
             Enum.all?(metadata, &is_atom/1) and opts[:sync] in [:async, :sync] and
             opts[:freshness] in [:strict, :eventual],
           do: raise(ArgumentError, "#{inspect(module)}: invalid collection declaration")

    %{
      name: name,
      label: Keyword.get(opts, :label, Phoenix.Naming.humanize(name)),
      sync: opts[:sync],
      freshness: opts[:freshness],
      retrieval: retrieval,
      chunk_by: if(retrieval, do: retrieval.chunk_by, else: :paragraph),
      exposure: Map.new(exposure, fn {key, value} -> {key, value == true} end),
      metadata: metadata
    }
  end

  defp retrieval!(nil), do: nil

  defp retrieval!(entries) do
    retrieval =
      Keyword.validate!(entries,
        chunk_by: :paragraph,
        strategy: :keyword,
        embeddings: false,
        external_embedding: false
      )

    Chunker.validate!(retrieval[:chunk_by])

    unless is_boolean(retrieval[:embeddings]) and is_boolean(retrieval[:external_embedding]) and
             retrieval[:strategy] == :keyword,
           do: raise(ArgumentError, "unsupported retrieval settings #{inspect(entries)}")

    Map.new(retrieval)
  end
end
