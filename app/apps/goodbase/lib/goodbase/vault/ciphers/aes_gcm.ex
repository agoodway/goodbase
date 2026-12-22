defmodule GoodBase.Vault.Ciphers.AESGCM do
  @moduledoc """
  The vault's `Cloak.Cipher`: AES-256-GCM with a 12-byte random IV, bound to
  its namespace and tag.

  Options are `key:` (32 bytes), `tag:` (such as `"GBV1.1a2b3c4d"`) and
  `namespace:`. A ciphertext is the Cloak-encoded tag, the IV, the 16-byte
  GCM tag and the encrypted bytes. The additional authenticated data is
  `"goodbase.vault.v1|<namespace>|<tag>"`, so a value moved to another
  namespace or relabelled with another tag does not decrypt.
  """

  @behaviour Cloak.Cipher

  alias Cloak.Tags.Encoder

  @iv_length 12
  @gcm_tag_length 16

  @impl true
  def encrypt(plaintext, opts) when is_binary(plaintext) do
    key = Keyword.fetch!(opts, :key)
    tag = Keyword.fetch!(opts, :tag)
    iv = :crypto.strong_rand_bytes(@iv_length)

    {ciphertext, gcm_tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plaintext, aad(opts), true)

    {:ok, Encoder.encode(tag) <> iv <> gcm_tag <> ciphertext}
  end

  @impl true
  def decrypt(ciphertext, opts) when is_binary(ciphertext) do
    prefix = Encoder.encode(Keyword.fetch!(opts, :tag))
    size = byte_size(prefix)

    with <<^prefix::binary-size(size), iv::binary-size(@iv_length),
           gcm_tag::binary-size(@gcm_tag_length), body::binary>> <- ciphertext,
         plaintext when is_binary(plaintext) <-
           :crypto.crypto_one_time_aead(
             :aes_256_gcm,
             Keyword.fetch!(opts, :key),
             iv,
             body,
             aad(opts),
             gcm_tag,
             false
           ) do
      {:ok, plaintext}
    else
      _other -> :error
    end
  end

  def decrypt(_ciphertext, _opts), do: :error

  @impl true
  def can_decrypt?(ciphertext, opts) when is_binary(ciphertext) do
    prefix = Encoder.encode(Keyword.fetch!(opts, :tag))
    size = byte_size(prefix)

    match?(
      <<^prefix::binary-size(size), _header::binary-size(@iv_length + @gcm_tag_length),
        _body::binary>>,
      ciphertext
    )
  end

  def can_decrypt?(_ciphertext, _opts), do: false

  defp aad(opts),
    do:
      "goodbase.vault.v1|" <>
        Keyword.fetch!(opts, :namespace) <> "|" <> Keyword.fetch!(opts, :tag)
end
