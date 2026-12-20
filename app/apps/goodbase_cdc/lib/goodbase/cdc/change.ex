defmodule GoodBase.CDC.Change do
  @moduledoc "Versioned, destination-specific change. Account scope is routing data."
  @enforce_keys [
    :stream,
    :lsn,
    :change_index,
    :occurred_at,
    :table,
    :operation,
    :account_id,
    :fields
  ]
  defstruct @enforce_keys

  @doc "Returns the string-keyed v1 wire representation."
  def serialize(%__MODULE__{} = change) do
    %{
      "version" => 1,
      "stream" => change.stream,
      "lsn" => change.lsn,
      "change_index" => change.change_index,
      "occurred_at" => DateTime.to_iso8601(change.occurred_at),
      "table" => change.table,
      "operation" => to_string(change.operation),
      "account_id" => change.account_id,
      "fields" => change.fields
    }
  end

  @doc "Fetches every selected field, rejecting unavailable values."
  def project(row, fields) do
    Map.new(fields, fn field -> {field, encode(Map.fetch!(row, field))} end)
  end

  @doc "Validates a non-null scalar identity."
  def required(row, field) do
    value = Map.fetch!(row, field)
    true = is_integer(value) or is_binary(value)
    value
  end

  @doc "Requires a canonical UUID."
  def account(row, field) do
    id = required(row, field)
    {:ok, ^id} = Ecto.UUID.cast(id)
    id
  end

  defp encode(%Decimal{} = value), do: Decimal.to_string(value, :normal)
  defp encode(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp encode(%Date{} = value), do: Date.to_iso8601(value)

  defp encode(value)
       when is_nil(value) or is_boolean(value) or is_binary(value) or is_number(value) or
              is_list(value) or is_map(value),
       do: value

  defp encode(_), do: raise("unavailable CDC value")
end
