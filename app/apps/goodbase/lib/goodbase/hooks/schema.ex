defmodule GoodBase.Hooks.Schema do
  @moduledoc "Closed field schemas and canonical identifiers for hook contracts."
  @reserved ~w(scope account_id plugin_id generation permissions impersonator account_user execution binding owner handler_id)

  @doc "Checks that a record has exactly the fields of its expected struct."
  @spec exact?(map(), map()) :: boolean()
  def exact?(record, template),
    do: map_size(record) == map_size(template) and Map.keys(record) -- Map.keys(template) == []

  @doc "Accepts canonical UUID strings only."
  @spec uuid?(term()) :: boolean()
  def uuid?(id), do: is_binary(id) and match?({:ok, ^id}, Ecto.UUID.cast(id))

  @doc "Checks a stable identifier without interning it."
  @spec id?(term()) :: boolean()
  def id?(id),
    do:
      is_binary(id) and byte_size(id) <= 128 and
        Regex.match?(~r/\A[a-z][a-z0-9_-]*(?:\.[a-z][a-z0-9_-]*)*\z/, id)

  @doc "Requires a namespace in addition to a canonical identifier."
  @spec key?(term()) :: boolean()
  def key?(id), do: id?(id) and String.contains?(id, ".")

  @doc "Checks a version or revision number."
  @spec positive?(term()) :: boolean()
  def positive?(n), do: is_integer(n) and n > 0

  @doc "Rejects improper lists before using list operations on port or callback results."
  @spec proper_list?(term()) :: boolean()
  def proper_list?(value), do: is_list(value) and not List.improper?(value)

  @doc "Checks a nonempty list of distinct allowed values."
  @spec subset?(term(), list()) :: boolean()
  def subset?(list, allowed), do: proper_list?(list) and list != [] and list -- allowed == []

  @doc "Validates a field declaration and excludes authority fields."
  @spec schema?(term()) :: boolean()
  def schema?(schema), do: is_non_struct_map(schema) and Enum.all?(schema, &field?/1)

  defp field?({name, type}),
    do: is_binary(name) and String.valid?(name) and name not in @reserved and type?(type)

  defp type?({:nullable, t}), do: type?(t)

  defp type?(t), do: t in [:string, :integer, :boolean]

  @doc "Checks all required fields and rejects additional keys."
  @spec valid?(term(), map()) :: boolean()
  def valid?(data, schema),
    do: is_non_struct_map(data) and map_size(data) == map_size(schema) and patch?(data, schema)

  @doc "Validates the supplied subset against a writable field schema."
  @spec patch?(term(), map()) :: boolean()
  def patch?(data, schema),
    do: is_non_struct_map(data) and Enum.all?(data, fn {k, v} -> value?(schema[k], v) end)

  defp value?({:nullable, t}, v), do: is_nil(v) or value?(t, v)

  defp value?(:integer, v), do: is_integer(v)

  defp value?(:boolean, v), do: is_boolean(v)

  defp value?(:string, v), do: is_binary(v) and String.valid?(v)

  defp value?(_, _), do: false
end
