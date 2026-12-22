defmodule GoodBase.VaultTest do
  use GoodBase.VaultCase, async: false

  alias Cloak.Tags.Encoder
  alias GoodBase.Vault.{DecryptError, NoKeyError}

  setup tags do
    GoodBase.DataCase.setup_sandbox(tags)
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))
    put_os_env("GOODBASE_VAULT_KEY_PREVIOUS", nil)
    put_os_env("GOODBASE_OFFLINE_PLAN", nil)
    declare([[id: "acme.secrets"], [id: "acme.other"], [id: "acme.checked", check_only: true]])
    load_vault!()
    :ok
  end

  test "round trips under the active key, with a fresh ciphertext each time" do
    assert {:ok, ciphertext} = Vault.encrypt("acme.secrets", "hello")

    assert String.starts_with?(
             ciphertext,
             Encoder.encode("GBV1." <> active("acme.secrets"))
           )

    assert Vault.encrypt!("acme.secrets", "hello") != ciphertext
    refute ciphertext =~ "hello"
    assert Vault.decrypt("acme.secrets", ciphertext) == {:ok, "hello"}
    assert Vault.decrypt!("acme.secrets", ciphertext) == "hello"
    assert Vault.decrypt!("acme.secrets", Vault.encrypt!("acme.secrets", "")) == ""
  end

  test "a value written under a previous key still decrypts after rotation" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:goodbase, :vault, :decrypt]])
    old_id = active("acme.secrets")
    ciphertext = Vault.encrypt!("acme.secrets", "hello")

    put_os_env("GOODBASE_VAULT_KEY", encoded_key(2))
    put_os_env("GOODBASE_VAULT_KEY_PREVIOUS", encoded_key(1))
    load_vault!()

    assert active("acme.secrets") != old_id
    assert Vault.status("acme.secrets").keys == [active("acme.secrets"), old_id]
    assert Vault.decrypt!("acme.secrets", ciphertext) == "hello"

    assert_received {[:goodbase, :vault, :decrypt], ^ref, %{count: 1},
                     %{namespace: "acme.secrets", key_id: ^old_id, active?: false}}

    rewritten = Vault.encrypt!("acme.secrets", "hello")
    put_os_env("GOODBASE_VAULT_KEY_PREVIOUS", nil)
    load_vault!()
    assert Vault.decrypt!("acme.secrets", rewritten) == "hello"

    assert {:error, %DecryptError{reason: :unknown_tag}} =
             Vault.decrypt("acme.secrets", ciphertext)
  end

  test "encrypting emits telemetry naming the active key" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:goodbase, :vault, :encrypt]])
    Vault.encrypt!("acme.secrets", "hello")
    id = active("acme.secrets")

    assert_received {[:goodbase, :vault, :encrypt], ^ref, %{count: 1},
                     %{namespace: "acme.secrets", key_id: ^id, active?: true}}
  end

  test "an undeclared namespace is an error" do
    assert {:error, %NoKeyError{namespace: "acme.nope", reason: :undeclared}} =
             Vault.encrypt("acme.nope", "x")

    assert {:error, %NoKeyError{reason: :undeclared}} = Vault.decrypt("acme.nope", "x")
    assert_raise NoKeyError, ~r/not declared/, fn -> Vault.encrypt!("acme.nope", "x") end
    assert_raise NoKeyError, fn -> Vault.hmac("acme.nope", "x") end
    assert_raise NoKeyError, fn -> Vault.status("acme.nope") end
  end

  test "a check-only namespace never encrypts" do
    assert {:error, %NoKeyError{reason: :no_key}} = Vault.encrypt("acme.checked", "x")
  end

  test "a value from another namespace or with an unknown tag does not decrypt" do
    other = Vault.encrypt!("acme.other", "hello")
    assert {:error, %DecryptError{reason: :unknown_tag}} = Vault.decrypt("acme.secrets", other)

    unknown = Encoder.encode("GBV1.00000000") <> :crypto.strong_rand_bytes(40)
    assert {:error, %DecryptError{reason: :unknown_tag}} = Vault.decrypt("acme.secrets", unknown)

    assert_raise DecryptError, ~r/no key for this value's tag/, fn ->
      Vault.decrypt!("acme.secrets", unknown)
    end
  end

  test "truncated, tampered and malformed ciphertexts are errors, never crashes" do
    ciphertext = Vault.encrypt!("acme.secrets", "hello")
    header = byte_size(Encoder.encode("GBV1." <> active("acme.secrets")))

    for size <- [header, header + 5, header + 27, byte_size(ciphertext) - 1] do
      truncated = binary_part(ciphertext, 0, size)
      assert {:error, %DecryptError{reason: :invalid}} = Vault.decrypt("acme.secrets", truncated)
    end

    <<head::binary-size(byte_size(ciphertext) - 1), last>> = ciphertext
    tampered = head <> <<Bitwise.bxor(last, 1)>>
    assert {:error, %DecryptError{reason: :invalid}} = Vault.decrypt("acme.secrets", tampered)

    assert_raise DecryptError, ~r/could not decrypt/, fn ->
      Vault.decrypt!("acme.secrets", tampered)
    end

    for malformed <- [<<>>, <<1>>, <<1, 2>>, <<1, 200>>, <<1, 255, 1>>, "hello", <<1, 129, 255>>] do
      assert {:error, %DecryptError{reason: :unknown_tag}} =
               Vault.decrypt("acme.secrets", malformed)
    end
  end

  test "hmac is deterministic per namespace and key" do
    mac = Vault.hmac("acme.secrets", "token")
    assert byte_size(mac) == 32
    assert Vault.hmac("acme.secrets", ["to", "ken"]) == mac
    assert Vault.hmac("acme.other", "token") != mac
    assert Vault.hmac("acme.secrets", "other") != mac

    put_os_env("GOODBASE_VAULT_KEY", encoded_key(2))
    put_os_env("GOODBASE_VAULT_KEY_PREVIOUS", encoded_key(1))
    load_vault!()
    assert Vault.hmac("acme.secrets", "token") != mac
  end

  test "hmac raises without an active key" do
    declare([[id: "acme.empty"]])
    put_os_env("GOODBASE_VAULT_KEY", nil)
    load_vault!()

    assert_raise NoKeyError, ~r/has no key/, fn -> Vault.hmac("acme.empty", "x") end
    assert {:error, %NoKeyError{reason: :no_key}} = Vault.decrypt("acme.empty", "x")
  end

  test "namespaces are sorted and status names every key" do
    names = Vault.namespaces()
    assert names == Enum.sort(names)
    assert Enum.all?(["acme.checked", "acme.other", "acme.secrets"], &(&1 in names))

    id = active("acme.secrets")

    assert %{namespace: "acme.secrets", active: ^id, keys: [^id], required: false} =
             Vault.status("acme.secrets")
  end

  defp active(namespace), do: Vault.status(namespace).active
end
