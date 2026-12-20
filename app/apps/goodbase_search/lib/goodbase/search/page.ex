defmodule GoodBase.Search.Page do
  @moduledoc "Independent, scope-bound keyset cursors for direct search."
  alias GoodBase.Search.Response
  alias GoodBaseWeb.Endpoint

  @salt "goodbase search: direct relevance v1"

  @doc "Checks continuation against the complete request before narrowing to one group."
  def resume(request, opts) do
    group = opts[:group]

    case opts[:after] do
      nil when is_nil(group) -> {:ok, request.inputs, nil}
      token when is_binary(token) -> decode(request, group, token)
      _ -> {:error, :invalid_cursor}
    end
  end

  defp decode(request, group, token) do
    digest = fingerprint(request)

    with {:ok, {^digest, name, position}} <-
           Phoenix.Token.decrypt(Endpoint, @salt, token, max_age: 3600),
         true <- group == if(request.grouped?, do: name),
         input when not is_nil(input) <-
           Enum.find(request.inputs, &(&1.resource.__search__().name == name)) do
      {:ok, [input], position}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp fingerprint(request),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(request, [:deterministic]))

  @doc "Allocates a response-wide budget in rounds, keeping continuation at the last emitted hit."
  def assemble(%{grouped?: false}, [{_, {:error, reason}}], _), do: {:error, reason}

  def assemble(%{grouped?: false} = request, [{definition, {:ok, rows, cap}}], _) do
    results = Enum.take(rows, cap)

    next =
      if length(rows) > cap and request.operation == :search,
        do: cursor(request, definition.name, position(results))

    {:ok, %Response{results: results, next_after: next, has_more?: next != nil}}
  end

  def assemble(request, pages, start) do
    counts = allocate(pages, request.limit)

    groups =
      Enum.map(pages, fn {definition, page} ->
        group(request, definition, page, Map.get(counts, definition.name, 0), start)
      end)

    warnings =
      for %{status: :failed} = group <- groups,
          do: %{resource: group.resource, reason: group.reason}

    results =
      for {definition, {:ok, rows, _}} <- pages,
          hit <- Enum.take(rows, Map.get(counts, definition.name, 0)),
          do: hit

    {:ok,
     %Response{
       groups: groups,
       results: results,
       warnings: warnings,
       partial?: warnings != [],
       has_more?: Enum.any?(groups, &(&1[:next_after] != nil))
     }}
  end

  defp allocate(pages, limit) do
    sizes =
      for {definition, {:ok, rows, cap}} <- pages, do: {definition.name, min(length(rows), cap)}

    1..limit
    |> Stream.flat_map(fn round -> for {name, size} <- sizes, size >= round, do: name end)
    |> Enum.take(limit)
    |> Enum.frequencies()
  end

  defp group(request, definition, {:error, reason}, _, start) do
    %{
      resource: definition.name,
      label: definition.label,
      status: :failed,
      reason: reason,
      retry_after: cursor(request, definition.name, start)
    }
  end

  defp group(request, definition, {:ok, rows, _}, count, _) do
    next =
      if length(rows) > count,
        do: cursor(request, definition.name, position(Enum.take(rows, count)))

    %{resource: definition.name, label: definition.label, status: :ok, next_after: next}
  end

  defp position([]), do: nil

  defp position(results) do
    hit = List.last(results)
    {hit.score, hit.id}
  end

  defp cursor(request, name, position),
    do: Phoenix.Token.encrypt(Endpoint, @salt, {fingerprint(request), name, position})
end
