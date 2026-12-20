defmodule GoodBase.Runtime.Production.IncidentService.Cursor do
  @moduledoc "Authenticated sealed-time keyset with a fixed database-time watermark and lifetime."

  @doc "Bind the page to the full reader grant and normalized filters without disclosing either."
  @spec open(binary(), map(), map(), DateTime.t()) :: {:ok, map()} | {:error, :invalid_request}
  def open(key, grant, args, now) do
    {token, filters} = Map.pop(args, "cursor")
    context = :erlang.term_to_binary({:production_incidents_v1, grant, filters}, [:deterministic])
    secret = :crypto.mac(:hmac, :sha256, key, context)
    verify(token, secret, now)
  end

  defp verify(nil, secret, now),
    do: {:ok, %{as_of: now, secret: secret, before: nil, remaining: nil}}

  defp verify(token, secret, now) when is_binary(token) and byte_size(token) <= 2048 do
    with {:ok, <<body::binary-size(54), mac::binary-size(32)>>} <-
           Base.url_decode64(token, padding: false),
         true <- Base.url_encode64(body <> mac, padding: false) == token,
         true <- Plug.Crypto.secure_compare(mac, :crypto.mac(:hmac, :sha256, secret, body)),
         <<stamp::64, sealed::64, remaining::16, id::binary>> = body,
         {:ok, at} <- DateTime.from_unix(stamp, :microsecond),
         {:ok, time} <- DateTime.from_unix(sealed, :microsecond),
         true <- DateTime.diff(now, at, :microsecond) in 0..59_999_999 do
      {:ok, %{as_of: at, secret: secret, before: {time, id}, remaining: remaining}}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp verify(_, _, _), do: {:error, :invalid_request}

  @doc "Sign the final returned row and the remaining scoped count to detect intervening expiry."
  @spec next(map(), struct(), non_neg_integer()) :: binary() | nil
  def next(_, _, 0), do: nil

  def next(page, row, remaining) do
    at = DateTime.to_unix(page.as_of, :microsecond)
    time = DateTime.to_unix(row.sealed_at, :microsecond)
    body = <<at::64, time::64, remaining::16, row.id::binary>>
    Base.url_encode64(body <> :crypto.mac(:hmac, :sha256, page.secret, body), padding: false)
  end
end
