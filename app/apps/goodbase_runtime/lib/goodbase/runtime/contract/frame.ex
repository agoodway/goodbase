defmodule GoodBase.Runtime.Contract.Frame do
  @moduledoc """
  One length-prefixed JSON object. The four header bytes are outside the limit.

  This layer checks structure, not operation semantics. Pass decoded requests to
  Request.validate/2 and encode only envelopes returned by Envelope. Depth counts
  containers including the outer object. Responses allow 16 for nested reports.
  """

  @type direction :: :request | :response

  @doc "Maximum body bytes, including all envelope fields."
  @spec limit(direction()) :: pos_integer()
  def limit(:request), do: 4096
  def limit(:response), do: 65_536

  defp depth(:request), do: 8
  defp depth(:response), do: 16

  @doc "Check the exact header before allocating or reading the body."
  @spec body_length(direction(), binary()) :: {:ok, pos_integer()} | {:error, :protocol_error}
  def body_length(direction, <<size::32>>) do
    if size in 1..limit(direction), do: {:ok, size}, else: {:error, :protocol_error}
  end

  def body_length(_, _), do: {:error, :protocol_error}

  @doc "Decode exactly one frame. Short reads and additional bytes are invalid."
  @spec decode(direction(), binary()) :: {:ok, map()} | {:error, :protocol_error}
  def decode(direction, <<header::binary-size(4), body::binary>>) do
    with {:ok, size} <- body_length(direction, header),
         ^size <- byte_size(body) do
      decode_body(direction, body)
    else
      _ -> {:error, :protocol_error}
    end
  end

  def decode(_, _), do: {:error, :protocol_error}

  @doc "Decode an already separated body, rejecting duplicates before map insertion."
  @spec decode_body(direction(), binary()) :: {:ok, map()} | {:error, :protocol_error}
  def decode_body(direction, body) do
    with true <- is_binary(body) and byte_size(body) in 1..limit(direction),
         {%{} = object, _, ""} <- :json.decode(body, {depth(direction), nil}, decoders()) do
      {:ok, object}
    else
      _ -> {:error, :protocol_error}
    end
  catch
    :error, _ -> {:error, :protocol_error}
    :throw, :invalid_json -> {:error, :protocol_error}
  end

  defp decoders do
    %{
      null: nil,
      integer: &integer/1,
      float: fn _ -> throw(:invalid_json) end,
      object_start: &enter(&1, %{}),
      object_push: &insert/3,
      object_finish: fn {_, map}, parent -> {map, parent} end,
      array_start: &enter(&1, []),
      array_push: fn item, {depth, list} -> {depth, [item | list]} end,
      array_finish: fn {_, list}, parent -> {Enum.reverse(list), parent} end
    }
  end

  defp enter({0, _}, _), do: throw(:invalid_json)
  defp enter({depth, _}, container), do: {depth - 1, container}

  defp insert(key, _, {_, map}) when is_map_key(map, key), do: throw(:invalid_json)
  defp insert(key, value, {depth, map}), do: {depth, Map.put(map, key, value)}

  defp integer(bytes) when byte_size(bytes) <= 17 do
    value = String.to_integer(bytes)
    if abs(value) <= 9_007_199_254_740_991, do: value, else: throw(:invalid_json)
  end

  defp integer(_), do: throw(:invalid_json)

  @doc "Frame an already projected object, measuring compact UTF-8 bytes."
  @spec encode(direction(), map()) :: {:ok, binary()} | {:error, atom()}
  def encode(direction, object) do
    with true <- is_map(object) and primitive?(object, depth(direction)),
         {:ok, body} <- Jason.encode(object) do
      prepend(direction, body)
    else
      _ -> {:error, :invalid_projection}
    end
  end

  defp prepend(direction, body) do
    cond do
      byte_size(body) <= limit(direction) -> {:ok, <<byte_size(body)::32, body::binary>>}
      direction == :response -> {:error, :response_too_large}
      true -> {:error, :invalid_request}
    end
  end

  defp primitive?(map, n) when is_map(map) and n > 0 and not is_struct(map) do
    Enum.all?(map, fn {k, v} -> is_binary(k) and primitive?(v, n - 1) end)
  end

  defp primitive?([], n), do: n > 0

  defp primitive?([h | t], n) when n > 0 and is_list(t),
    do: primitive?(h, n - 1) and primitive?(t, n)

  defp primitive?(i, _) when is_integer(i), do: abs(i) <= 9_007_199_254_740_991
  defp primitive?(v, _), do: is_binary(v) or v in [true, false, nil]
end
