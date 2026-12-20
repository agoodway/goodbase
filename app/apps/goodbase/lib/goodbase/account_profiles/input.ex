defmodule GoodBase.AccountProfiles.Input do
  @moduledoc "Shared decoding for LiveView, REST and MCP. Only known field names become atoms."
  alias GoodBase.AccountProfiles.{Command, Query}

  @doc "Decode a proposed change from external parameters."
  @spec command(map()) :: {:ok, Command.t()} | {:error, atom()}
  def command(params), do: decode(Command, Command.actions(), params)

  @doc "Decode a paginated inspection request."
  @spec query(map()) :: {:ok, Query.t()} | {:error, atom()}
  def query(params), do: decode(Query, Query.actions(), params)

  defp decode(module, actions, params) when is_map(params) do
    fields = Map.new(Map.keys(Map.from_struct(struct(module))), &{Atom.to_string(&1), &1})

    with true <- params["action"] in actions,
         true <- Enum.all?(Map.keys(params), &Map.has_key?(fields, &1)) do
      Enum.reduce_while(params, {:ok, struct(module)}, fn {name, value}, {:ok, result} ->
        decode_field(result, Map.fetch!(fields, name), value)
      end)
    else
      _ -> {:error, :invalid_input}
    end
  end

  defp decode(_, _, _), do: {:error, :invalid_input}

  defp decode_field(result, field, value) do
    case parse(field, value) do
      {:ok, parsed} -> {:cont, {:ok, Map.replace!(result, field, parsed)}}
      :error when field == :expires_at -> {:halt, {:error, :invalid_expiry}}
      :error -> {:halt, {:error, :invalid_input}}
    end
  end

  defp parse(field, id)
       when field in [:account_id, :profile_id, :replacement_id] and is_binary(id) and
              byte_size(id) == 36,
       do: Ecto.UUID.cast(id)

  defp parse(:account_ids, ids) when is_list(ids) and ids != [] do
    if Enum.all?(ids, &match?({:ok, _}, parse(:account_id, &1))),
      do: {:ok, ids |> Enum.map(&Ecto.UUID.cast!/1) |> Enum.uniq()},
      else: :error
  end

  defp parse(:retain_keys, keys) when is_list(keys) do
    if Enum.all?(keys, &is_binary/1), do: {:ok, keys}, else: :error
  end

  defp parse(:expires_at, iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> :error
    end
  end

  defp parse(field, number) when field in [:page, :page_size] and is_binary(number) do
    case Integer.parse(number) do
      {n, ""} -> parse(field, n)
      _ -> :error
    end
  end

  defp parse(:page, n) when is_integer(n) and n in 1..1_000_000, do: {:ok, n}
  defp parse(:page_size, n) when is_integer(n) and n in 1..100, do: {:ok, n}

  defp parse(field, value) when field in [:internal, :unreviewed] and is_boolean(value),
    do: {:ok, value}

  defp parse(field, value)
       when field in [:action, :label, :key, :search, :reason] and is_binary(value),
       do: {:ok, value}

  defp parse(:value, value), do: {:ok, value}
  defp parse(:values, values) when is_map(values), do: {:ok, values}
  defp parse(_, _), do: :error
end
