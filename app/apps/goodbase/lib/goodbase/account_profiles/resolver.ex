defmodule GoodBase.AccountProfiles.Resolver do
  @moduledoc "Resolves an active snapshot at a single UTC instant. Storage excludes expired temporary values."
  alias GoodBase.AccountProfiles.{Catalog, Decision, Definition, Store}
  @layers [:locks, :temporary, :permanent, :profile_admin, :profile_file, :global, :installation]

  @doc "Reads authoritative policy for an account."
  @spec resolve(String.t(), String.t(), DateTime.t()) :: {:ok, Decision.t()} | {:error, term()}
  def resolve(id, key, %DateTime{} = at) when is_binary(id) do
    case Catalog.fetch(key) do
      :error -> {:error, {:unknown_key, key}}
      {:ok, d} -> decide(d, Store.layers(id, at))
    end
  end

  def resolve(_, _, _), do: {:error, :invalid_account}

  @doc "Resolves a definition against active layers, including a proposed preview snapshot."
  @spec decide(Definition.t(), map()) :: {:ok, Decision.t()} | {:error, term()}
  def decide(d, layers) when is_map(layers) do
    keys = candidates(d)

    {source, key, value} =
      Enum.find_value(@layers, {:builtin, d.key, d.default}, fn layer ->
        values = Map.get(layers, layer, %{})
        matches = for k <- keys, Map.has_key?(values, k), do: {layer, k, Map.fetch!(values, k)}
        winner(layer, matches)
      end)

    if Definition.valid?(d, value) do
      {:ok,
       %Decision{
         key: d.key,
         value: value,
         source: source,
         source_key: key,
         locked: source == :locks,
         revision: layers[:revision],
         next_transition: layers[:next_transition]
       }}
    else
      {:error, {:invalid_value, key}}
    end
  end

  def decide(_, {:error, _} = error), do: error

  defp candidates(%{key: key, operation: %{surface: surface, group: group}}),
    do: [key, "#{surface}.group.#{group}", to_string(surface)]

  defp candidates(%{key: key, type: :exposure}) do
    case String.split(key, ".group.", parts: 2) do
      [surface, _] -> [key, surface]
      _ -> [key]
    end
  end

  defp candidates(d), do: [d.key]

  defp winner(:locks, matches),
    do: Enum.max_by(matches, fn {_, _, v} -> restriction(v) end, fn -> nil end)

  defp winner(_, matches), do: List.first(matches)
  defp restriction("deny"), do: 2
  defp restriction("read_only"), do: 1
  defp restriction(_), do: 0
end
