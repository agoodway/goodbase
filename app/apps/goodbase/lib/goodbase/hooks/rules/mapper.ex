defmodule GoodBase.Hooks.RuleEngine.Mapper do
  @moduledoc false
  alias GoodBase.Hooks.RuleEngine.Compiler
  alias GoodBase.Hooks.Schema

  @doc "Checks one projected value against the declared type, bounds and nullability."
  def scalar?(nil, s), do: s[:nullable] == true
  def scalar?(v, %{type: :boolean}), do: is_boolean(v)
  def scalar?(v, %{type: :uuid}), do: Schema.uuid?(v)
  def scalar?(v, %{type: :enum, values: xs}), do: is_binary(v) and v in xs
  def scalar?(v, %{type: :integer} = s), do: is_integer(v) and v >= low(s) and v <= high(s)

  def scalar?(v, %{type: :string} = s),
    do: is_binary(v) and byte_size(v) >= low(s) and byte_size(v) <= high(s) and String.valid?(v)

  defp low(s), do: s[:min] || if(s.type == :integer, do: -9_223_372_036_854_775_808, else: 0)
  defp high(s), do: s[:max] || if(s.type == :integer, do: 9_223_372_036_854_775_807, else: 1024)
  defp required(s), do: Map.get(s, :required, true)

  @doc "Checks a closed map of values for unknown keys and missing required inputs."
  def valid?(values, schema) do
    is_non_struct_map(values) and Map.keys(values) -- Map.keys(schema) == [] and
      Enum.all?(schema, fn {k, s} ->
        if Map.has_key?(values, k), do: scalar?(values[k], s), else: not required(s)
      end)
  end

  @doc "Checks literal and field mappings, including permission to export fields to durable jobs."
  def validate(m, c) when is_non_struct_map(m) and map_size(m) <= 16 do
    if Map.keys(m) -- Map.keys(c.inputs) != [], do: throw(:invalid)

    Enum.reduce_while(c.inputs, :ok, fn {k, s}, _ ->
      case mapping(Map.fetch(m, k), s, c) do
        true -> {:cont, :ok}
        false -> {:halt, Compiler.invalid("/then/inputs/" <> k, :invalid_mapping)}
        :range -> {:halt, Compiler.invalid("/then/inputs/" <> k, :out_of_range)}
      end
    end)
  end

  def validate(_, _), do: Compiler.invalid("/then/inputs")
  defp mapping(:error, s, _), do: not required(s) or Map.has_key?(s, :default)

  defp mapping({:ok, %{"literal" => v} = m}, s, _) when map_size(m) == 1,
    do: s[:literal] == true and (scalar?(v, s) || :range)

  defp mapping({:ok, %{"field" => id} = m}, s, c) when map_size(m) == 1,
    do: mappable?(id, s, c.fields, c.handler.kind)

  defp mapping(_, _, _), do: false

  @doc "Checks a projected source against a destination using the same rules as document validation."
  def mappable?(id, s, fields, kind) do
    f = fields[id]

    id in (s[:from] || []) and f[:mapping] == true and
      (kind != :emit or f[:durable] == true) and
      compatible?(f, s)
  end

  defp compatible?(f, s) do
    f.type == s.type and (required(f) or not required(s)) and
      (f[:nullable] != true or s[:nullable] == true) and low(f) >= low(s) and high(f) <= high(s) and
      (s.type != :enum or f.values -- s.values == [])
  end

  @doc "Resolves validated mappings from a projected sample and applies declared defaults."
  def map(m, sample, schema) do
    Enum.reduce(schema, %{}, fn {k, s}, acc ->
      result =
        case m[k] do
          %{"literal" => v} -> {:ok, v}
          %{"field" => id} -> Map.fetch(sample, id)
          nil -> :error
        end

      case result do
        {:ok, v} -> Map.put(acc, k, v)
        :error -> default(acc, k, s)
      end
    end)
  end

  defp default(acc, k, %{default: v}), do: Map.put(acc, k, v)
  defp default(acc, _, _), do: acc

  @doc "Copies only declared source fields into the public field namespace."
  def project(data, fields) do
    for {id, s} <- fields, Map.has_key?(data, s.source), into: %{}, do: {id, data[s.source]}
  end
end
