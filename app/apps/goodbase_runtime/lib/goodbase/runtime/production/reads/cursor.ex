defmodule GoodBase.Runtime.Production.Reads.Cursor do
  @moduledoc "Authenticated keysets. Keep tenant watermarks and internal counters off the wire."
  alias GoodBase.Runtime.Production.TenantGrant

  @doc "Open a continuation only for the same reader, generation, boot and normalized filters."
  @spec open(binary(), TenantGrant.grant(), map(), DateTime.t()) ::
          {:ok, map()} | {:error, :invalid_request}
  def open(secret, grant, params, now) do
    {token, filters} = Map.pop(params, "cursor")
    aad = :erlang.term_to_binary({:production_history_v1, grant, filters}, [:deterministic])
    cursor = %{key: secret, aad: aad, time: DateTime.to_unix(now, :microsecond), opts: %{}}
    if token, do: decode(cursor, token), else: {:ok, cursor}
  end

  defp decode(cursor, token) do
    with {:ok, <<iv::binary-size(12), tag::binary-size(16), encrypted::binary>> = bytes} <-
           Base.url_decode64(token, padding: false),
         ^token <- Base.url_encode64(bytes, padding: false),
         <<time::64, mark::64, at::binary-size(27), id::binary-size(69)>> <-
           :crypto.crypto_one_time_aead(
             :aes_256_gcm,
             cursor.key,
             iv,
             encrypted,
             cursor.aad,
             tag,
             false
           ),
         true <- (cursor.time - time) in 0..59_999_999 do
      {:ok, %{cursor | time: time, opts: %{as_of: mark, before: {at, id}}}}
    else
      _ -> {:error, :invalid_request}
    end
  end

  @doc "Preserve the initial watermark and expiry across all pages."
  @spec encode(map(), map() | nil) :: binary() | nil
  def encode(_, nil), do: nil

  def encode(cursor, %{as_of: mark, before: {at, id}}) do
    iv = :crypto.strong_rand_bytes(12)
    bytes = <<cursor.time::64, mark::64, at::binary, id::binary>>

    {encrypted, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, cursor.key, iv, bytes, cursor.aad, true)

    Base.url_encode64(iv <> tag <> encrypted, padding: false)
  end
end
