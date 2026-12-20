defmodule GoodBase.WebMCP.Schema do
  @moduledoc "The closed, flat JSON Schema subset accepted for browser reads."

  @doc "Checks the complete schema before advertising it."
  @spec supported?(term()) :: boolean()
  def supported?(
        %{"type" => "object", "properties" => fields, "additionalProperties" => false} = schema
      )
      when is_map(fields) do
    required = Map.get(schema, "required", [])

    only?(schema, ~w(type properties required additionalProperties)) and
      distinct?(required) and Enum.all?(required, &Map.has_key?(fields, &1)) and
      Enum.all?(fields, fn {key, field} ->
        is_binary(key) and String.valid?(key) and field?(field)
      end)
  end

  def supported?(_), do: false

  defp only?(map, keys), do: Map.drop(map, keys) == %{}
  defp distinct?(values), do: is_list(values) and Enum.uniq(values) == values

  defp field?(%{"type" => type} = field) when type in ~w(string boolean integer) do
    only?(field, ~w(type enum maxLength)) and limit?(field) and choices?(field)
  end

  defp field?(_), do: false

  defp limit?(%{"maxLength" => limit, "type" => type}),
    do: type == "string" and is_integer(limit) and limit >= 0

  defp limit?(_), do: true

  defp choices?(%{"enum" => values} = field),
    do: values != [] and distinct?(values) and Enum.all?(values, &matches?(field, &1))

  defp choices?(_), do: true

  @doc "Validates arguments against a previously checked schema."
  @spec valid?(map(), term()) :: boolean()
  def valid?(%{"properties" => fields} = schema, args) when is_map(args) do
    Enum.all?(Map.get(schema, "required", []), &Map.has_key?(args, &1)) and
      Enum.all?(args, fn {key, value} -> allowed?(fields[key], value) end)
  end

  def valid?(_, _), do: false

  defp allowed?(field, value),
    do: matches?(field, value) and (not Map.has_key?(field, "enum") or value in field["enum"])

  defp matches?(%{"type" => "boolean"}, value), do: is_boolean(value)
  defp matches?(%{"type" => "integer"}, value), do: is_integer(value)

  defp matches?(%{"type" => "string"} = field, value) when is_binary(value) do
    String.valid?(value) and
      (not Map.has_key?(field, "maxLength") or
         length(String.to_charlist(value)) <= field["maxLength"])
  end

  defp matches?(_, _), do: false
end
