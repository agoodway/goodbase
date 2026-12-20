defmodule GoodBase.Runtime.Contract.Fields do
  @moduledoc "Closed scalar and object checks shared by local requests and projections."

  @doc "Check a full P1 handle without interning external names."
  @spec id?(:worktree | :runtime | :build | :process | :component, term()) :: boolean()
  def id?(:worktree, <<"wt_", hex::binary-size(64)>>), do: hex?(hex)
  def id?(:build, <<"build_", hex::binary-size(32)>>), do: hex?(hex)
  def id?(:runtime, <<"ri_", hex::binary-size(32)>>), do: hex?(hex)
  def id?(:process, <<"pr_", hex::binary-size(32)>>), do: hex?(hex)

  def id?(:component, value) when is_binary(value) and byte_size(value) <= 63 do
    case :binary.split(value, ".") do
      [namespace, key] -> name?(namespace) and name?(key)
      _ -> false
    end
  end

  def id?(_, _), do: false

  defp hex?(hex), do: Regex.match?(~r/\A[0-9a-f]+\z/, hex)

  @doc "Provider namespace, component key or metric name."
  def name?(value),
    do:
      is_binary(value) and byte_size(value) <= 31 and Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, value)

  @doc "A nonnegative JSON-safe integer."
  def count?(value), do: value in 0..9_007_199_254_740_991

  @doc "A real UTC instant with exactly three fractional digits."
  def timestamp?(
        <<_::binary-size(10), "T", _::binary-size(8), ".", _::binary-size(3), "Z">> = value
      ) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, 0} -> DateTime.to_iso8601(datetime) == value
      _ -> false
    end
  end

  def timestamp?(_), do: false

  @doc "Check every required field and exclude all other keys."
  def object?(map, schema) when is_map(map) and map_size(map) == map_size(schema) do
    Enum.all?(schema, fn {key, check} ->
      Map.has_key?(map, key) and check.(Map.fetch!(map, key))
    end)
  end

  def object?(_, _), do: false

  @doc "Bound traversal even on improper or exceptionally long in-VM lists."
  def list?([], _, _), do: true

  def list?([head | tail], cap, check) when cap > 0,
    do: check.(head) and list?(tail, cap - 1, check)

  def list?(_, _, _), do: false
end
