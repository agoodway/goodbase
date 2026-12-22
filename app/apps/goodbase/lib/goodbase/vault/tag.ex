defmodule GoodBase.Vault.Tag do
  @moduledoc """
  Frames every stored value with the tag of the key that wrote it:
  a version byte `1`, the tag's length in one byte, the tag, then the
  cipher's output. The vault reads the tag to pick the key, so a cipher
  only encrypts and decrypts the bytes after it. This format is stored with
  every value and must never change.
  """

  @version 1

  @doc "Prefixes `body` with `tag`, which is 1 to 255 bytes."
  @spec wrap(binary(), binary()) :: binary()
  def wrap(tag, body) when is_binary(tag) and byte_size(tag) in 1..255 and is_binary(body),
    do: <<@version, byte_size(tag), tag::binary, body::binary>>

  @doc "Splits a framed value into its tag and body, or `:error` when it is not framed."
  @spec unwrap(binary()) :: {:ok, binary(), binary()} | :error
  def unwrap(<<@version, size, tag::binary-size(size), body::binary>>) when size > 0,
    do: {:ok, tag, body}

  def unwrap(_value), do: :error
end
