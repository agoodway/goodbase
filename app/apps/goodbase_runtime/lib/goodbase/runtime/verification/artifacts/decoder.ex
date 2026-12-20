defmodule GoodBase.Runtime.Verification.Artifacts.Decoder do
  @moduledoc """
  Strict JSON object decoder for verifier inputs. The OTP decoder callbacks
  enforce the depth limit while parsing, before building nested containers.
  """

  @doc "Rejects duplicate decoded keys, non-integer numbers and unsafe integers."
  @spec decode(term(), pos_integer(), atom()) :: {:ok, map()} | {:error, atom()}
  def decode(bytes, limit, error) when is_binary(bytes) and byte_size(bytes) <= limit do
    decoders = %{
      null: nil,
      integer: &integer/1,
      float: fn _ -> throw(:invalid_json) end,
      object_start: &start(&1, %{}),
      object_push: &insert/3,
      object_finish: fn {_, object}, parent -> {object, parent} end,
      array_start: &start(&1, []),
      array_push: fn item, {depth, items} -> {depth, [item | items]} end,
      array_finish: fn {_, items}, parent -> {Enum.reverse(items), parent} end
    }

    case :json.decode(bytes, {0, nil}, decoders) do
      {object, _, ""} when is_map(object) -> {:ok, object}
      _ -> {:error, error}
    end
  rescue
    ErlangError -> {:error, error}
    ArgumentError -> {:error, error}
  catch
    :invalid_json -> {:error, error}
  end

  def decode(_, _, error), do: {:error, error}

  defp start({12, _}, _), do: throw(:invalid_json)
  defp start({depth, _}, value), do: {depth + 1, value}

  defp insert(key, _, {_, object}) when is_map_key(object, key), do: throw(:invalid_json)
  defp insert(key, value, {depth, object}), do: {depth, Map.put(object, key, value)}

  defp integer(bytes) when byte_size(bytes) <= 17 do
    value = String.to_integer(bytes)
    if abs(value) <= 9_007_199_254_740_991, do: value, else: throw(:invalid_json)
  end

  defp integer(_), do: throw(:invalid_json)
end
