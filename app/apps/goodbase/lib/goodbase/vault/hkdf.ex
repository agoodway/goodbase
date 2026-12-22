defmodule GoodBase.Vault.HKDF do
  @moduledoc """
  HKDF with HMAC-SHA256 (RFC 5869), which OTP's `:crypto` does not provide.
  """

  @hash_length 32

  @doc """
  Derives `length` bytes from input keying material `ikm` with `salt` and
  context `info`. `length` is at most 8160 (255 SHA-256 blocks).
  """
  @spec derive(binary(), binary(), binary(), pos_integer()) :: binary()
  def derive(ikm, salt, info, length \\ 32)
      when is_binary(ikm) and is_binary(salt) and is_binary(info) and is_integer(length) and
             length > 0 and length <= 255 * @hash_length do
    prk = :crypto.mac(:hmac, :sha256, salt, ikm)
    expand(prk, info, length, 1, <<>>, [])
  end

  defp expand(prk, info, length, counter, previous, acc) do
    block = :crypto.mac(:hmac, :sha256, prk, [previous, info, counter])
    acc = [acc, block]

    if counter * @hash_length >= length do
      acc |> IO.iodata_to_binary() |> binary_part(0, length)
    else
      expand(prk, info, length, counter + 1, block, acc)
    end
  end
end
