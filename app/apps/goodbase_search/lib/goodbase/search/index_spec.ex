defmodule GoodBase.Search.IndexSpec do
  @moduledoc """
  Compiles a resource's `index do ... end` block. Settings are validated while
  the resource compiles, so unsupported freshness promises fail at setup.
  """

  alias GoodBase.Search.Indexing.Chunker

  @keys [
    :track,
    :sync,
    :freshness,
    :preload,
    :metadata,
    :watch,
    :account,
    :language,
    :retrieval,
    :embeddings,
    :external_embedding,
    :chunk_by,
    :version
  ]
  @functions [:content, :retrieval_content, :title]

  @doc "Splits the block into data settings and quoted function sources."
  def parse!(block, caller) do
    statements =
      case block do
        {:__block__, _, statements} -> statements
        statement -> [statement]
      end

    Enum.reduce(statements, {[], %{}}, fn
      {:chunk_by, _, [mode, opts]}, {entries, functions} ->
        if Keyword.has_key?(entries, :chunk_by), do: raise(ArgumentError, "duplicate chunk_by")
        {[{:chunk_by, {Macro.expand(mode, caller), opts}} | entries], functions}

      {:depends_on, _, [name | rest]}, {entries, functions} ->
        opts = List.first(rest, [])
        {[{:depends_on, {name, opts}} | entries], functions}

      {key, _, [value]}, {entries, functions} when key in @functions or key in @keys ->
        if Keyword.has_key?(entries, key),
          do: raise(ArgumentError, "duplicate index setting #{key}")

        value = expand(key, value, caller)

        if key in @functions and function_ast?(value),
          do: {[{key, :function} | entries], Map.put(functions, key, value)},
          else: {[{key, value} | entries], functions}

      other, _ ->
        raise ArgumentError, "invalid index setting #{Macro.to_string(other)}"
    end)
    |> then(fn {entries, functions} -> {Enum.reverse(entries), functions} end)
  end

  defp expand(:chunk_by, value, caller), do: Macro.expand(value, caller)
  defp expand(_, value, _), do: value

  defp function_ast?({:&, _, _}), do: true
  defp function_ast?({:fn, _, _}), do: true
  defp function_ast?(_), do: false

  @doc "Validates settings against the schema and the resource's field declarations."
  def build!(entries, base, display, functions) do
    schema = base.schema
    deps = for {:depends_on, dep} <- entries, do: dependency!(schema, dep, base)
    if Enum.uniq_by(deps, & &1.name) != deps, do: raise(ArgumentError, "duplicate dependency")
    opts = Keyword.delete(entries, :depends_on)

    index =
      %{
        track: choice!(opts, :track, :automatic, [:automatic, :explicit, :scheduled]),
        sync: choice!(opts, :sync, :async, [:async, :sync, :manual]),
        freshness: choice!(opts, :freshness, :strict, [:strict, :eventual]),
        chunk_by: Chunker.validate!(Keyword.get(opts, :chunk_by, :paragraph)),
        embeddings: choice!(opts, :embeddings, false, [true, false]),
        external_embedding: choice!(opts, :external_embedding, false, [true, false]),
        account: account!(schema, opts),
        metadata: metadata!(schema, opts),
        language: language!(schema, opts),
        weighted: weighted(base),
        custom_content: Keyword.get(opts, :content) == :function,
        retrieval: Keyword.get(opts, :retrieval, false) == true,
        dependencies: deps,
        table: schema.__schema__(:source),
        version: Keyword.get(opts, :version, 1)
      }
      |> combination!()
      |> embedding_content!(functions)
      |> Map.put(:title, title(opts, base, display))
      |> preload!(schema, opts)
      |> strict!()
      |> watch!(schema, opts)

    Map.put(index, :definition_version, definition_version(index))
  end

  defp combination!(%{track: :scheduled, freshness: :strict}),
    do: raise(ArgumentError, "track :scheduled requires explicit freshness :eventual")

  defp combination!(%{track: track, sync: sync}) when track != :explicit and sync != :async,
    do:
      raise(
        ArgumentError,
        "#{track} tracking runs asynchronously; use track :explicit for sync #{inspect(sync)}"
      )

  defp combination!(%{embeddings: true, retrieval: false}),
    do: raise(ArgumentError, "embeddings require retrieval")

  defp combination!(index), do: index

  defp embedding_content!(%{embeddings: false} = index, _), do: index

  defp embedding_content!(index, functions) do
    callback =
      functions[:retrieval_content] || functions[:content] ||
        raise ArgumentError,
              "embeddings require an explicit retrieval_content or content callback"

    Map.put(index, :embedding_content, Macro.to_string(callback))
  end

  defp account!(schema, opts) do
    fields = schema.__schema__(:fields)

    account =
      Keyword.get_lazy(opts, :account, fn -> if :account_id in fields, do: :account_id end)

    if account &&
         (account not in fields or
            schema.__schema__(:type, account) not in [:binary_id, Ecto.UUID]),
       do: raise(ArgumentError, "index account #{inspect(account)} must be a UUID field")

    account
  end

  defp metadata!(schema, opts) do
    metadata = Keyword.get(opts, :metadata, [])
    columns!(schema, metadata, "metadata")
    metadata
  end

  defp language!(schema, opts) do
    language = Keyword.get(opts, :language)

    unless is_nil(language) or is_binary(language) or language in schema.__schema__(:fields),
      do: raise(ArgumentError, "index language must be a field or a literal")

    language
  end

  defp weighted(base) do
    for {_, spec} <- base.fields, not is_function(spec.source) do
      {List.wrap(spec.source), weight(spec.weight)}
    end
  end

  defp title(opts, base, display) do
    title = Keyword.get(opts, :title, Keyword.get(display, :title, elem(hd(base.fields), 0)))

    cond do
      title == :function or function_ast?(title) -> :function
      is_atom(title) -> field_source(base, title)
      is_list(title) -> title
      true -> :function
    end
  end

  defp field_source(base, name) do
    case Keyword.fetch(base.fields, name) do
      {:ok, %{source: source}} when not is_function(source) -> List.wrap(source)
      _ -> [name]
    end
  end

  defp paths(%{custom_content: true, title: title}), do: title_paths(title)

  defp paths(index), do: Enum.map(index.weighted, &elem(&1, 0)) ++ title_paths(index.title)

  defp title_paths(:function), do: []
  defp title_paths(path), do: [path]

  defp preload!(index, schema, opts) do
    inferred = for [_, _ | _] = path <- paths(index), do: preload_path(path)
    preload = Enum.uniq(List.wrap(opts[:preload]) ++ inferred)

    for name <- preload,
        !schema.__schema__(:association, preload_name(name)),
        do: raise(ArgumentError, "unknown preload #{inspect(name)}")

    Map.put(index, :preload, preload)
  end

  defp preload_path([name, _field]), do: name
  defp preload_path([name | rest]), do: {name, [preload_path(rest)]}

  defp strict!(%{track: :automatic, freshness: :strict} = index) do
    covered = Map.new(index.dependencies, &{&1.name, [&1.related_key | &1.fields]})

    missing =
      Enum.reject(index.preload, fn
        {name, []} -> Map.has_key?(covered, name)
        {_name, _nested} -> false
        name -> Map.has_key?(covered, name)
      end)

    unwatched =
      for [name, field] = path <- paths(index), field not in Map.get(covered, name, []), do: path

    case missing ++ unwatched do
      [] ->
        index

      missing ->
        raise ArgumentError,
              "automatic strict tracking cannot prove invalidation for #{inspect(missing)}; " <>
                "declare depends_on, use freshness :eventual or explicit refresh"
    end
  end

  defp strict!(index), do: index

  defp watch!(index, schema, opts) do
    [pk] = schema.__schema__(:primary_key)
    watch = Enum.uniq(watched(index, schema, opts) ++ List.wrap(index.account) ++ [pk])
    Map.put(index, :watch, watch)
  end

  defp watched(index, schema, opts) do
    cond do
      Keyword.has_key?(opts, :watch) ->
        watch = Keyword.fetch!(opts, :watch)
        columns!(schema, watch, "watch")
        watch

      index.custom_content or index.title == :function or opts[:retrieval_content] == :function ->
        schema.__schema__(:fields)

      true ->
        for([name] <- paths(index), do: name) ++
          index.metadata ++
          for(%{cardinality: :belongs_to, key: key} <- index.dependencies, do: key) ++
          List.wrap(if is_atom(index.language), do: index.language)
    end
  end

  defp preload_name({name, _}), do: name
  defp preload_name(name), do: name

  defp choice!(opts, key, default, allowed) do
    value = Keyword.get(opts, key, default)
    unless value in allowed, do: raise(ArgumentError, "invalid index #{key} #{inspect(value)}")
    value
  end

  defp columns!(schema, names, label) do
    unless is_list(names) and Enum.all?(names, &(&1 in schema.__schema__(:fields))),
      do: raise(ArgumentError, "unknown #{label} fields #{inspect(names)}")
  end

  defp weight(:highest), do: "A"
  defp weight(:high), do: "B"
  defp weight(:normal), do: "C"
  defp weight(:low), do: "D"

  defp dependency!(schema, {name, opts}, base) do
    opts = Keyword.validate!(opts, fields: [])
    fields = Keyword.fetch!(opts, :fields)

    case schema.__schema__(:association, name) do
      %Ecto.Association.ManyToMany{where: [], join_where: [], preload_order: []} = assoc ->
        inferred = for {_, %{source: [^name, field]}} <- base.fields, do: field
        many!(schema, assoc, Enum.uniq(fields ++ inferred))

      %Ecto.Association.BelongsTo{where: []} = assoc ->
        columns!(assoc.related, fields, "dependency")

        if fields == [],
          do: raise(ArgumentError, "depends_on #{inspect(name)} needs fields to watch")

        %{
          name: name,
          cardinality: :belongs_to,
          table: assoc.related.__schema__(:source),
          key: assoc.owner_key,
          related_key: assoc.related_key,
          key_type: schema.__schema__(:type, assoc.owner_key),
          fields: fields
        }

      %Ecto.Association.Has{where: []} = assoc ->
        columns!(assoc.related, fields, "dependency")

        %{
          name: name,
          cardinality: if(assoc.cardinality == :one, do: :has_one, else: :has_many),
          table: assoc.related.__schema__(:source),
          key: assoc.owner_key,
          related_key: assoc.related_key,
          fields: Enum.uniq(fields ++ [assoc.related_key])
        }

      nil ->
        raise ArgumentError, "unknown association #{inspect(name)}"

      _ ->
        raise ArgumentError,
              "depends_on #{inspect(name)} needs a plain belongs_to, has_one, has_many or many_to_many; " <>
                "refresh other dependencies explicitly"
    end
  end

  defp many!(schema, assoc, fields) do
    [{owner, pk}, {related, fk}] = assoc.join_keys
    join = assoc.join_through
    columns!(assoc.related, fields, "dependency")

    unless fields != [] and plain_key?(schema, pk) and plain_key?(assoc.related, fk) and
             assoc.queryable == assoc.related and
             (is_binary(join) or is_nil(join.__schema__(:prefix))) do
      raise ArgumentError,
            "many_to_many needs watched fields and plain primary keys; refresh explicitly"
    end

    column = fn field ->
      if is_binary(join), do: field, else: join.__schema__(:field_source, field)
    end

    table = if is_binary(join), do: join, else: join.__schema__(:source)

    %{
      name: assoc.field,
      cardinality: :many_to_many,
      table: assoc.related.__schema__(:source),
      key: pk,
      related_key: fk,
      fields: fields,
      membership: "#{assoc.field}/members",
      join_table: table,
      owner_column: column.(owner),
      related_column: column.(related)
    }
  end

  defp plain_key?(schema, field) do
    schema.__schema__(:primary_key) == [field] and is_nil(schema.__schema__(:prefix)) and
      schema.__schema__(:type, field) in [:id, :integer, :binary_id, Ecto.UUID, :string]
  end

  defp definition_version(index) do
    index
    |> Map.drop([:table, :external_embedding, :embeddings])
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
    |> then(&"#{index.version}-#{&1}")
  end
end
