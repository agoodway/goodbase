defmodule GoodBase.Vault.Ciphers.AESGCMTest do
  use ExUnit.Case, async: true

  alias GoodBase.Vault.Ciphers.AESGCM

  @key :crypto.hash(:sha256, "aes gcm test key")
  @opts [key: @key, tag: "GBV1.1a2b3c4d", namespace: "agent.approvals"]

  test "round-trips and lays out tag, IV, GCM tag and ciphertext" do
    assert {:ok, ciphertext} = AESGCM.encrypt("secret", @opts)

    assert <<1, 13, "GBV1.1a2b3c4d", iv::binary-12, gcm_tag::binary-16, body::binary>> =
             ciphertext

    aad = "goodbase.vault.v1|agent.approvals|GBV1.1a2b3c4d"

    assert :crypto.crypto_one_time_aead(:aes_256_gcm, @key, iv, body, aad, gcm_tag, false) ==
             "secret"

    assert AESGCM.can_decrypt?(ciphertext, @opts)
    assert AESGCM.decrypt(ciphertext, @opts) == {:ok, "secret"}
  end

  test "uses a fresh IV for every value" do
    assert AESGCM.encrypt("secret", @opts) != AESGCM.encrypt("secret", @opts)
  end

  test "does not decrypt under another namespace" do
    {:ok, ciphertext} = AESGCM.encrypt("secret", @opts)

    assert AESGCM.decrypt(ciphertext, Keyword.put(@opts, :namespace, "agent.other")) == :error
  end

  test "does not decrypt when the tag is swapped for another of the same key" do
    {:ok, ciphertext} = AESGCM.encrypt("secret", @opts)
    tampered = String.replace(ciphertext, "GBV1.1a2b3c4d", "GBV1.ffffffff")
    tampered_opts = Keyword.put(@opts, :tag, "GBV1.ffffffff")

    assert AESGCM.can_decrypt?(tampered, tampered_opts)
    refute AESGCM.can_decrypt?(tampered, @opts)
    assert AESGCM.decrypt(tampered, tampered_opts) == :error
    assert AESGCM.decrypt(tampered, @opts) == :error
  end

  test "rejects a flipped ciphertext bit, a wrong key and truncated input" do
    {:ok, ciphertext} = AESGCM.encrypt("secret", @opts)
    size = byte_size(ciphertext) - 1
    <<head::binary-size(size), last>> = ciphertext

    assert AESGCM.decrypt(head <> <<Bitwise.bxor(last, 1)>>, @opts) == :error

    assert AESGCM.decrypt(ciphertext, Keyword.put(@opts, :key, :crypto.hash(:sha256, "other"))) ==
             :error

    assert AESGCM.decrypt(binary_part(ciphertext, 0, 20), @opts) == :error
    refute AESGCM.can_decrypt?(<<>>, @opts)
    refute AESGCM.can_decrypt?(binary_part(ciphertext, 0, 20), @opts)
  end
end
