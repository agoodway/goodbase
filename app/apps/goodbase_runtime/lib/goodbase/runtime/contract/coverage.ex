defmodule GoodBase.Runtime.Contract.Coverage do
  @moduledoc "Group fixed omission reasons while preserving unknown counts and truncation."

  alias GoodBase.Runtime.Contract.Fields

  @sections ~w(discovery instances build_id apps checks nodes supervision processes process components component metrics observation diagnostics verification trace history)
  @bounds ~w(sample_limit row_limit byte_limit timeout scan_limit discovery_limit)
  @codes @bounds ++
           ~w(process_gone unsupported_subtree remote_child reference_limit unavailable
                       unsafe_endpoint identity_mismatch stale_instance unsupported_version protocol_error disconnected busy)

  @doc "Build coverage for a successful projection, retaining first-occurrence order."
  @spec project(String.t(), list()) :: {:ok, map()} | {:error, :invalid_projection}
  def project(scope, gaps) do
    if Fields.list?(gaps, 10_000, &valid?/1) do
      {:ok,
       %{
         "scope" => scope,
         "complete" => gaps == [],
         "truncated" => Enum.any?(gaps, &(&1["code"] in @bounds)),
         "gaps" => group(gaps)
       }}
    else
      {:error, :invalid_projection}
    end
  end

  defp valid?(gap) do
    Fields.object?(gap, %{
      "section" => &(&1 in @sections),
      "code" => &(&1 in @codes),
      "count" => &(is_nil(&1) or Fields.count?(&1))
    })
  end

  defp group(gaps) do
    counts =
      Enum.reduce(gaps, %{}, fn gap, acc ->
        Map.update(acc, key(gap), gap["count"], &add(&1, gap["count"]))
      end)

    groups = gaps |> Enum.uniq_by(&key/1) |> Enum.map(&Map.put(&1, "count", counts[key(&1)]))

    if length(groups) > 16 do
      Enum.take(groups, 15) ++ [%{"section" => "other", "code" => "other", "count" => nil}]
    else
      groups
    end
  end

  defp key(gap), do: {gap["section"], gap["code"]}

  defp add(a, b) when is_integer(a) and is_integer(b) and a + b <= 9_007_199_254_740_991,
    do: a + b

  defp add(_, _), do: nil
end
