defmodule GoodBase.Runtime.Production.IncidentService.Cursor do
  @moduledoc "Authenticated time and ID keyset with a fixed database-time watermark and lifetime."

  # Body bytes before the optional 34-byte matching-set seal, which only
  # example cursors carry.
  @position 54

  @doc "Bind the page to the full reader grant and normalized filters without disclosing either."
  @spec open(binary(), map(), map(), DateTime.t()) :: {:ok, map()} | {:error, :invalid_request}
  def open(key, grant, args, now) do
    {token, filters} = Map.pop(args, "cursor")
    context = :erlang.term_to_binary({:production_incidents_v1, grant, filters}, [:deterministic])
    secret = :crypto.mac(:hmac, :sha256, key, context)
    verify(token, secret, now)
  end

  defp verify(nil, secret, now),
    do: {:ok, %{as_of: now, secret: secret, before: nil, remaining: nil, set: nil}}

  defp verify(token, secret, now) when is_binary(token) and byte_size(token) <= 2048 do
    with {:ok, signed} <- Base.url_decode64(token, padding: false),
         size when size in [@position, @position + 34] <- byte_size(signed) - 32,
         <<body::binary-size(size), mac::binary>> = signed,
         true <- Base.url_encode64(body <> mac, padding: false) == token,
         true <- Plug.Crypto.secure_compare(mac, :crypto.mac(:hmac, :sha256, secret, body)),
         <<stamp::64, sealed::64, remaining::16, id::binary-size(36), set::binary>> = body,
         {:ok, at} <- DateTime.from_unix(stamp, :microsecond),
         {:ok, time} <- DateTime.from_unix(sealed, :microsecond),
         true <- DateTime.diff(now, at, :microsecond) in 0..59_999_999 do
      before = {time, id}
      {:ok, %{as_of: at, secret: secret, before: before, remaining: remaining, set: set(set)}}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp verify(_, _, _), do: {:error, :invalid_request}

  defp set(<<>>), do: nil
  defp set(<<total::16, digest::binary-size(32)>>), do: {total, digest}

  @doc "Sign the final returned row and the remaining scoped count to detect intervening expiry."
  @spec next(map(), struct(), non_neg_integer()) :: binary() | nil
  def next(_, _, 0), do: nil

  def next(page, row, remaining), do: encode(page, row.sealed_at, row.id, remaining, <<>>)

  @doc "Count and digest a whole ordered set of row keys, under the page's own secret."
  @spec seal(map(), [term()]) :: {non_neg_integer(), binary()}
  def seal(page, keys) do
    data = :erlang.term_to_binary({:matching_set_v1, keys}, [:deterministic])
    {length(keys), :crypto.mac(:hmac, :sha256, page.secret, data)}
  end

  @doc """
  Sign the sort time and ID of the final returned row when pages are not in sealed
  order, with the seal of the whole matching set those pages were cut from.
  """
  @spec sign(map(), DateTime.t(), binary(), pos_integer(), {non_neg_integer(), binary()}) ::
          binary()
  def sign(page, sorted_at, id, remaining, {total, digest}),
    do: encode(page, sorted_at, id, remaining, <<total::16, digest::binary>>)

  defp encode(page, sorted_at, id, remaining, set) do
    at = DateTime.to_unix(page.as_of, :microsecond)
    time = DateTime.to_unix(sorted_at, :microsecond)
    body = <<at::64, time::64, remaining::16, id::binary, set::binary>>
    Base.url_encode64(body <> :crypto.mac(:hmac, :sha256, page.secret, body), padding: false)
  end
end
