defmodule GoodBase.Runtime.Diagnostics.Report.Limits do
  @moduledoc false

  alias GoodBase.Runtime.Contract.Frame

  @rows ~w(invocations findings renders owners orphaned repos)
  @details ~w(groups by_repo finding_ids queries)
  @reserve 2048

  @doc "Trim nested details and rows to the reply budget while preserving scalar facts and omission counts."
  def fit(data, limit) do
    {report, clipped} = clip(data, limit, limit)
    report = Map.put(report, "truncated", clipped)

    if fits?(report) do
      finish(report, clipped, false)
    else
      shrink(data, limit, min(limit, 3), clipped)
    end
  end

  defp shrink(data, rows, details, clipped) do
    {report, _} = clip(data, rows, details)
    report = Map.put(report, "truncated", true)

    cond do
      fits?(report) -> finish(report, clipped, true)
      details > 0 -> shrink(data, rows, div(details, 2), clipped)
      rows > 1 -> shrink(data, div(rows, 2), 0, clipped)
      true -> {:error, :limit_exceeded}
    end
  end

  defp fits?(report) do
    IO.iodata_length(Jason.encode_to_iodata!(report)) <= Frame.limit(:response) - @reserve
  end

  defp clip(data, rows, details) do
    {data, clipped} = collections(data, @rows, rows, details)
    {coverage, lost} = collections(data["coverage"], ["gaps"], rows, details)
    data = Map.put(data, "coverage", coverage)

    if data["focus"] do
      {focus, trimmed} = detail(data["focus"], details)
      {Map.put(data, "focus", focus), clipped or lost or trimmed}
    else
      {data, clipped or lost}
    end
  end

  defp collections(map, fields, limit, details) do
    Enum.reduce(fields, {map, false}, fn field, {acc, clipped} ->
      case Map.fetch(map, field) do
        {:ok, list} ->
          kept = Enum.take(list, limit)
          omitted = length(list) - length(kept)

          {items, nested} = trim_details(kept, details)

          result = Map.merge(acc, %{field => items, ("omitted_" <> field) => omitted})
          {result, clipped or nested or omitted > 0}

        :error ->
          {acc, clipped}
      end
    end)
  end

  defp trim_details(kept, details) do
    Enum.map_reduce(kept, false, fn row, lost ->
      {item, trimmed} = detail(row, details)
      {item, lost or trimmed}
    end)
  end

  defp detail(row, limit) when is_map(row) do
    {item, clipped} = collections(Map.drop(row, ~w(query_ids path)), @details, limit, limit)
    {item, clipped or Map.get(row, "omitted_sites", 0) > 0}
  end

  defp detail(value, _), do: {value, false}

  defp finish(report, clipped, bytes) do
    coverage = report["coverage"]

    gaps =
      for {true, code} <- [
            {coverage["scan_limit"], "scan_limit"},
            {coverage["status"] != "complete", "unavailable"},
            {clipped, "row_limit"},
            {bytes, "byte_limit"}
          ],
          do: %{"section" => "observation", "code" => code, "count" => nil}

    {:ok, report, gaps}
  end
end
