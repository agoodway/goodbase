defmodule GoodBase.Search.Indexing.Extract do
  @moduledoc """
  Reads a source, its preloads and dependency epochs from one database
  snapshot and builds the text to index. Never trusts write-time structs.
  """
  import Ecto.Query
  alias GoodBase.Repo
  alias GoodBase.Search.Indexing.{Chunker, Store}
  alias GoodBase.Search.Maintenance

  @doc """
  Runs `fun` in a repeatable-read, read-only transaction. Inside an existing
  transaction (explicit synchronous indexing) it uses the caller's view.
  """
  def snapshot(fun) do
    if Repo.in_transaction?(), do: fun.(), else: isolated(fun)
  end

  defp isolated(fun) do
    case Repo.transaction(fn -> repeatable(fun) end) do
      {:ok, value} ->
        value

      {:error, :sandbox_savepoint} ->
        {:ok, value} = Repo.transaction(fun)
        value
    end
  end

  defp repeatable(fun) do
    case Repo.query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [], log: false) do
      {:ok, _} ->
        fun.()

      {:error, %Postgrex.Error{postgres: %{code: :active_sql_transaction}} = error} ->
        if Repo.config()[:pool] == Ecto.Adapters.SQL.Sandbox,
          do: Repo.rollback(:sandbox_savepoint),
          else: raise(error)

      {:error, error} ->
        raise error
    end
  end

  @doc "Returns `:deleted` or the extracted document for the claimed identity."
  def run(target, claim) do
    snapshot(fn ->
      case read(target, claim) do
        nil ->
          :deleted

        source ->
          Map.put(build(target, source), :active_hash, Store.active_hash(claim.id))
      end
    end)
  end

  defp read(%{kind: :collection} = target, claim) do
    case Store.query!(
           """
           SELECT title, content, format, metadata FROM search_collection_originals
           WHERE account_id = $1::text::uuid AND collection = $2 AND external_id = $3
           """,
           [claim.account, target.key, claim.source_id]
         ).rows do
      [[title, content, format, metadata]] ->
        %{title: title, content: content, format: format, metadata: metadata}

      [] ->
        nil
    end
  end

  defp read(target, claim) do
    %{schema: schema, pk: pk, index: index} = target

    with {:ok, id} <- Ecto.Type.cast(schema.__schema__(:type, pk), claim.source_id),
         record when not is_nil(record) <-
           Repo.one(from(r in schema, where: field(r, ^pk) == ^id), log: false),
         true <- account(record, index) == claim.account do
      record
    else
      _ -> nil
    end
  end

  @doc false
  def account(_, %{account: nil}), do: nil
  def account(record, %{account: field}), do: record |> Map.fetch!(field) |> text()

  defp build(%{kind: :collection} = target, original) do
    chunks = Chunker.chunk(original.content, target.chunk_by, original.format)
    metadata = original.metadata
    weighted = %{"A" => original.title || "", "C" => original.content}

    finish(target, %{
      title: original.title,
      content: original.content,
      metadata: metadata,
      language: metadata["language"],
      weighted: weighted,
      chunks: chunks,
      dependencies: %{}
    })
  end

  defp build(target, record) do
    %{index: index, module: module} = target
    # Under READ COMMITTED, a later epoch could otherwise certify an older preload.
    dependencies = dependencies(target, record)
    record = Repo.preload(record, index.preload, log: false)
    functions = module.__index__()
    title = title(index, module, functions, record)
    {content, weighted} = content(index, functions, record, title)

    finish(target, %{
      title: title,
      content: content,
      metadata: Map.new(index.metadata, &{Atom.to_string(&1), json(Map.fetch!(record, &1))}),
      language: language(index.language, record),
      weighted: weighted,
      chunks: chunks(index, functions, record, content),
      dependencies: dependencies
    })
  end

  defp title(%{title: :function}, module, functions, record) do
    fun = functions[:title] || Keyword.fetch!(elem(module.__presentation__(), 0), :title)
    text(fun.(record))
  end

  defp title(%{title: path}, _, _, record), do: join(values(record, path))

  defp content(%{custom_content: true}, functions, record, title) do
    content = text(functions.content.(record)) || ""
    {content, %{"A" => title || "", "C" => content}}
  end

  defp content(index, _, record, title) do
    parts =
      for {path, weight} <- index.weighted,
          value = join(values(record, path)),
          value not in [nil, ""],
          do: {weight, value}

    weighted =
      parts
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {weight, texts} -> {weight, Enum.join(texts, "\n")} end)
      |> Map.update("A", title || "", &Enum.join([title || "", &1], "\n"))

    {Enum.map_join(parts, "\n\n", &elem(&1, 1)), weighted}
  end

  defp chunks(index, %{retrieval_content: fun}, record, _content) do
    Chunker.chunk(text(fun.(record)) || "", index.chunk_by)
  end

  defp chunks(index, _functions, _record, content), do: Chunker.chunk(content, index.chunk_by)

  defp language(field, record) when is_atom(field) and not is_nil(field),
    do: text(Map.fetch!(record, field))

  defp language(value, _record), do: value

  defp finish(target, extraction) do
    spans =
      if target.kind == :resource and Map.has_key?(target.module.__index__(), :retrieval_content),
        do: Enum.map(extraction.chunks, &{&1.section, &1.text, &1[:start], &1[:end]}),
        else: Enum.map(extraction.chunks, &{&1.section, &1.text})

    hashed =
      {extraction.title, extraction.weighted, extraction.metadata, extraction.language, spans,
       target.definition_version, target.retrieval}

    Map.merge(extraction, %{
      hash: :crypto.hash(:sha256, :erlang.term_to_binary(hashed, [:deterministic])),
      definition_version: target.definition_version,
      retrievable: target.retrieval
    })
  end

  @doc "Dependency epoch keys shared with generated triggers."
  def dependency_key(target_key, dependency, parent),
    do: "#{target_key}:#{dependency}:#{parent}"

  defp dependencies(target, record) do
    owner_epochs = owner_and_membership_epochs(target, record)
    Map.merge(owner_epochs, joined_member_epochs(target, record))
  end

  defp owner_and_membership_epochs(target, record) do
    keys =
      for dep <- target.index.dependencies,
          parent = Map.fetch!(record, dep.key),
          not is_nil(parent),
          do: dependency_key(target.key, dep[:membership] || dep.name, text(parent))

    Store.epochs(keys)
  end

  defp joined_member_epochs(target, record) do
    related =
      for %{cardinality: :many_to_many} = dep <- target.index.dependencies,
          [id] <- member_ids_including_dangling(target, dep, record),
          do: dependency_key(target.key, dep.name, id)

    Store.epochs(related)
  end

  defp member_ids_including_dangling(target, dep, record) do
    type = Maintenance.sql_type(target.schema, dep.key)

    Store.query!(
      """
      SELECT DISTINCT "#{dep.related_column}"::text FROM "#{dep.join_table}"
      WHERE "#{dep.owner_column}" = CAST($1::text AS #{type}) AND "#{dep.related_column}" IS NOT NULL
      """,
      [text(Map.fetch!(record, dep.key))]
    ).rows
  end

  defp values(nil, _), do: []
  defp values(records, path) when is_list(records), do: Enum.flat_map(records, &values(&1, path))
  defp values(record, [field]), do: List.wrap(Map.fetch!(record, field))
  defp values(record, [assoc | rest]), do: values(Map.fetch!(record, assoc), rest)

  defp join(values) do
    case values |> Enum.map(&text/1) |> Enum.reject(&(&1 in [nil, ""])) do
      [] -> nil
      texts -> Enum.join(texts, "\n")
    end
  end

  defp text(nil), do: nil
  defp text(value) when is_binary(value), do: value
  defp text(value), do: to_string(value)

  defp json(value)
       when is_nil(value) or is_binary(value) or is_number(value) or is_boolean(value),
       do: value

  defp json(value) when is_atom(value), do: Atom.to_string(value)
  defp json(value), do: to_string(value)
end
