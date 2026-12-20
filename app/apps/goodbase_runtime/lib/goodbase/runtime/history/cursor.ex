defmodule GoodBase.Runtime.History.Cursor do
  @moduledoc "Generation-authenticated, bounded JSON positions for local history readers."

  @doc "Signs a versioned position with the current recorder key."
  @spec encode(map(), binary()) :: binary()
  def encode(position, key) do
    body = Jason.encode!(Map.put(position, "version", 1))
    mac = :crypto.mac(:hmac, :sha256, key, body)
    token = Base.url_encode64(mac <> body, padding: false)
    true = byte_size(token) <= 1024
    token
  end

  @doc "Checks the signature before decoding JSON. A lost key requires a fresh traversal."
  @spec decode(term(), binary()) :: {:ok, map()} | {:error, atom()}
  def decode(token, key) when is_binary(token) and byte_size(token) <= 1024 do
    with {:ok, <<mac::binary-size(32), body::binary>> = raw} <-
           Base.url_decode64(token, padding: false),
         ^token <- Base.url_encode64(raw, padding: false),
         :ok <- authenticate(mac, body, key),
         {:ok, %{"version" => 1} = pos} <- Jason.decode(body) do
      {:ok, pos}
    else
      :expired -> {:error, :cursor_expired}
      _ -> {:error, :invalid_cursor}
    end
  end

  def decode(_, _), do: {:error, :invalid_cursor}

  defp authenticate(mac, body, key) do
    if :crypto.hash_equals(mac, :crypto.mac(:hmac, :sha256, key, body)), do: :ok, else: :expired
  end
end
