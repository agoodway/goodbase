defmodule GoodBase.Search.Passages do
  @moduledoc "Version-bound citations and expansion over the live authorized chunk relation."
  import Ecto.Query
  alias GoodBase.{Repo, Search}
  alias GoodBase.Search.{Catalog, Indexed, Result}

  @doc "Positions are immutable within a document version."
  def id(version, position), do: "#{version}:#{position}"

  @doc "Reads the active document or the exact cited window, including its center."
  def read(scope, inputs, source_id, window) when is_binary(source_id) do
    query = from c in chunks(scope, inputs), where: c.id == ^source_id

    query =
      case window do
        nil ->
          query

        {version, position, radius} ->
          where(
            query,
            [c],
            c.version_id == ^version and c.position >= ^(position - radius) and
              c.position <= ^(position + radius)
          )
      end

    rows = Repo.all(query, log: false)

    if rows != [] and (is_nil(window) or Enum.any?(rows, &(&1.position == elem(window, 1)))),
      do: {:ok, present(rows, scope, inputs)},
      else: {:error, :unavailable}
  end

  def read(_, _, _, _), do: {:error, :unavailable}

  @doc "Rebuilds the exact similarity prompt from passages visible to this scope."
  def seed(scope, inputs, id) do
    with {:ok, rows} <- read(scope, inputs, id, nil) do
      text =
        rows
        |> Enum.map_join("\n", & &1.content)
        |> String.codepoints()
        |> Enum.take(8000)
        |> Enum.join()

      {:ok, text, id}
    end
  end

  defp chunks(scope, inputs) do
    from c in subquery(Indexed.authorized_chunks(scope, inputs)),
      order_by: [asc: c.position],
      select: %{
        resource: c.resource,
        id: c.id,
        version: c.version_id,
        position: c.position,
        section: c.section,
        title: c.title,
        text: c.text,
        start: c.start_offset,
        end: c.end_offset,
        metadata: %{"url" => fragment("?->>'url'", c.metadata)},
        score: 0.0
      }
  end

  @doc "Preserves ranking while removing duplicate and overlapping spans of the same version."
  def select(scope, inputs, rows, opts) do
    cap = Keyword.get(opts, :max_per_document, 3)
    limit = Keyword.get(opts, :limit, 8)

    rows
    |> neighbors(scope, inputs, Keyword.get(opts, :surrounding_chunks, 0))
    |> Enum.reduce_while([], fn row, acc ->
      same = Enum.filter(acc, &(&1.version == row.version))

      cond do
        length(acc) == limit -> {:halt, acc}
        length(same) >= cap or Enum.any?(same, &overlap?(&1, row)) -> {:cont, acc}
        true -> {:cont, [row | acc]}
      end
    end)
    |> Enum.reverse()
    |> present(scope, inputs)
  end

  defp overlap?(a, b) do
    a.position == b.position or a.text == b.text or
      (is_integer(a.start) and is_integer(a.end) and is_integer(b.start) and is_integer(b.end) and
         a.start < b.end and b.start < a.end)
  end

  defp neighbors(rows, _, _, 0), do: rows
  defp neighbors([], _, _, _), do: []

  defp neighbors(rows, scope, inputs, radius) do
    predicate =
      Enum.reduce(rows, false, fn row, acc ->
        dynamic(
          [c],
          ^acc or
            (c.version_id == ^row.version and c.position >= ^(row.position - radius) and
               c.position <= ^(row.position + radius))
        )
      end)

    adjacent =
      chunks(scope, inputs)
      |> where(^predicate)
      |> Repo.all(log: false)
      |> Enum.group_by(& &1.version)

    Enum.flat_map(rows, fn row ->
      [
        row
        | Enum.filter(
            Map.get(adjacent, row.version, []),
            &(abs(&1.position - row.position) <= radius)
          )
      ]
    end)
  end

  @doc "Returns related records without exposing passage text or metadata."
  def records(rows, scope, inputs) do
    rows
    |> present(scope, inputs)
    |> Enum.map(fn row ->
      row
      |> Map.take([:resource, :source_id, :version, :title, :path, :score])
      |> Map.put(:id, row.source_id)
    end)
  end

  defp present(rows, scope, inputs) do
    targets = Map.new(inputs, fn {target, input} -> {target.key, {target, input}} end)

    paths =
      rows
      |> Enum.group_by(&to_string(&1.resource))
      |> Enum.flat_map(fn {key, group} ->
        {target, input} = Map.fetch!(targets, key)
        paths(scope, target, input, group)
      end)
      |> Map.new()

    for row <- rows,
        key = to_string(row.resource),
        {target, _} = Map.fetch!(targets, key),
        {:ok, path} <- [Map.fetch(paths, path_key(target, row))] do
      row = public_offsets(row, target)

      %{
        id: id(row.version, row.position),
        resource: String.to_existing_atom(key),
        source_id: row.id,
        version: row.version,
        position: row.position,
        section: row.section,
        title: title(target, row.title),
        start: row.start,
        end: row.end,
        content: row.text,
        score: row.score,
        path: safe_path(path)
      }
    end
  end

  @doc "Retrieval-only spans support overlap checks but do not locate text in the human index."
  def public_offsets(row, %{kind: :resource, module: module}) do
    if Map.has_key?(module.__index__(), :retrieval_content),
      do: %{row | start: nil, end: nil},
      else: row
  end

  def public_offsets(row, _target), do: row

  defp title(%{kind: :collection}, title), do: title

  defp title(target, title) do
    if Catalog.granted?(target.module, :retrieval_title), do: title
  end

  defp path_key(%{kind: :collection} = target, row), do: {target.key, row.id, row.version}
  defp path_key(target, row), do: {target.key, row.id}

  defp paths(scope, %{kind: :collection} = target, input, rows) do
    if :url in target.metadata do
      {known, missing} = Enum.split_with(rows, &match?(%{metadata: %{"url" => _}}, &1))
      paths = Enum.map(known, &{path_key(target, &1), &1.metadata["url"]})
      paths ++ current_urls(scope, target, input, missing)
    else
      Enum.map(rows, &{path_key(target, &1), nil})
    end
  end

  defp paths(scope, target, input, rows) do
    type = target.schema.__schema__(:type, target.pk)
    ids = for row <- rows, {:ok, id} <- [Ecto.Type.cast(type, row.id)], do: id

    scope
    |> Search.query(target.module, %{input | term: ""})
    |> exclude(:select)
    |> exclude(:order_by)
    |> exclude(:preload)
    |> where([r], field(r, ^target.pk) in ^ids)
    |> Repo.all(log: false)
    |> Enum.map(&%{record: &1, score: 0.0})
    |> Result.present(target.module, :retrieval, "")
    |> Enum.map(&{path_key(target, &1), &1.path})
  end

  defp current_urls(_, _, _, []), do: []

  defp current_urls(scope, target, input, rows) do
    versions = Enum.map(rows, & &1.version)

    from(c in subquery(Indexed.authorized_chunks(scope, [{target, input}])),
      where: c.version_id in ^versions,
      distinct: true,
      select: {c.id, c.version_id, fragment("?->>'url'", c.metadata)}
    )
    |> Repo.all(log: false)
    |> Enum.map(fn {id, version, url} -> {{target.key, id, version}, url} end)
  end

  defp safe_path(path) when is_binary(path) do
    if Regex.match?(~r{\A(?:/(?![/\\])|https?://)[^\x00-\x20\\]*\z}i, path), do: path
  end

  defp safe_path(_), do: nil
end
