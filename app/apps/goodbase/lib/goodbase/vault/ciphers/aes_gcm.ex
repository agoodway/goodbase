defmodule GoodBase.Vault.Ciphers.AESGCM do
  @moduledoc """
  The vault's default `GoodBase.Vault.Cipher`: AES-256-GCM with a 12-byte
  random IV, bound to its namespace and tag.

  Options are `key:` (32 bytes), `tag:` (such as `"GBV1.1a2b3c4d"`) and
  `namespace:`. The output is the IV, the 16-byte GCM tag and the encrypted
  bytes. The additional authenticated data is
  `"goodbase.vault.v1|<namespace>|<tag>"`, so a value moved to another
  namespace or relabelled with another tag does not decrypt.
  """

  @behaviour GoodBase.Vault.Cipher

  @iv_length 12
  @gcm_tag_length 16

  @impl true
  def encrypt(plaintext, opts) when is_binary(plaintext) do
    iv = :crypto.strong_rand_bytes(@iv_length)

    {ciphertext, gcm_tag} =
      :crypto.crypto_one_time_aead(
        :aes_256_gcm,
        Keyword.fetch!(opts, :key),
        iv,
        plaintext,
        aad(opts),
        true
      )

    {:ok, iv <> gcm_tag <> ciphertext}
  end

  @impl true
  def decrypt(
        <<iv::binary-size(@iv_length), gcm_tag::binary-size(@gcm_tag_length), body::binary>>,
        opts
      ) do
    case :crypto.crypto_one_time_aead(
           :aes_256_gcm,
           Keyword.fetch!(opts, :key),
           iv,
           body,
           aad(opts),
           gcm_tag,
           false
         ) do
      plaintext when is_binary(plaintext) -> {:ok, plaintext}
      _error -> :error
    end
  end

  def decrypt(_body, _opts), do: :error

  defp aad(opts),
    do:
      "goodbase.vault.v1|" <>
        Keyword.fetch!(opts, :namespace) <> "|" <> Keyword.fetch!(opts, :tag)
end
