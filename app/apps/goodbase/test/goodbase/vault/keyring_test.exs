defmodule GoodBase.Vault.KeyringTest do
  use GoodBase.VaultCase, async: false

  alias GoodBase.Vault.Ciphers.AESGCM
  alias GoodBase.Vault.Keyring
  alias GoodBase.Vault.KeySources.Envelope
  alias GoodBase.VaultCase.FakeKMS

  @id "test.secrets"
  @dedicated "GOODBASE_VAULT_KEY_TEST__SECRETS"
  @envelope "TEST_WRAPPED_KEY"

  defmodule NotACipher do
    @moduledoc false
    def encrypt(plaintext, _opts), do: {:ok, plaintext}
  end

  defmodule StubCipher do
    @moduledoc false
    @behaviour GoodBase.Vault.Cipher

    @impl true
    def encrypt(plaintext, _opts), do: {:ok, plaintext}

    @impl true
    def decrypt(body, _opts), do: {:ok, body}
  end

  defmodule FailingSource do
    @moduledoc false
    @behaviour GoodBase.Vault.KeySource

    @impl true
    def fetch(_ns, opts), do: Keyword.fetch!(opts, :result)
  end

  setup do
    for name <- [
          "GOODBASE_VAULT_KEY",
          "GOODBASE_VAULT_KEY_PREVIOUS",
          @dedicated,
          @dedicated <> "_PREVIOUS",
          @envelope,
          @envelope <> "_PREVIOUS"
        ] do
      put_os_env(name, nil)
    end

    put_vault_config(namespaces: %{})
    :ok
  end

  defp ns(attrs \\ []), do: struct!(Namespace, [id: @id, owner: {:user, "test"}] ++ attrs)

  defp kid(key),
    do: :crypto.hash(:sha256, key) |> Base.encode16(case: :lower) |> binary_part(0, 8)

  defp hkdf_one_block(ikm, salt, info) do
    prk = :crypto.mac(:hmac, :sha256, salt, ikm)
    :crypto.mac(:hmac, :sha256, prk, info <> <<1>>)
  end

  defp summary(keys), do: Enum.map(keys, &{&1.tag, &1.state, &1.source})

  test "a namespace without keys resolves to an empty keyring" do
    assert Keyring.resolve(ns()) == {:ok, []}
  end

  test "key_id/1 is the first 8 hex characters of the SHA-256" do
    assert Keyring.key_id(<<0::256>>) == "66687aad"
    assert Keyring.key_id(key(1)) == kid(key(1))
  end

  test "derives the namespace key from GOODBASE_VAULT_KEY and its previous key" do
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))
    put_os_env("GOODBASE_VAULT_KEY_PREVIOUS", encoded_key(2))

    derived = hkdf_one_block(key(1), "goodbase.vault.v1", @id <> "|enc")
    previous = hkdf_one_block(key(2), "goodbase.vault.v1", @id <> "|enc")

    assert {:ok, [active, old]} = Keyring.resolve(ns())

    assert %Key{id: id, tag: tag, state: :active, source: :derived} = active
    assert id == kid(derived)
    assert tag == "GBV1." <> kid(derived)
    assert active.cipher == {AESGCM, key: derived, tag: tag, namespace: @id}

    assert %Key{state: :decrypt_only, source: :derived} = old
    assert old.tag == "GBV1." <> kid(previous)

    {module, opts} = active.cipher
    {:ok, ciphertext} = module.encrypt("hello", opts)
    assert module.decrypt(ciphertext, opts) == {:ok, "hello"}
  end

  test "derived keys differ per namespace" do
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))

    {:ok, [a]} = Keyring.resolve(ns())
    {:ok, [b]} = Keyring.resolve(ns(id: "test.other"))
    assert a.id != b.id
  end

  test "key: :dedicated ignores GOODBASE_VAULT_KEY" do
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))
    assert Keyring.resolve(ns(key: :dedicated)) == {:ok, []}

    put_os_env(@dedicated, encoded_key(3))

    assert {:ok, [%Key{source: :dedicated_env, state: :active}]} =
             Keyring.resolve(ns(key: :dedicated))
  end

  test "a dedicated key is active and the derived key decrypt-only" do
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))
    put_os_env(@dedicated, encoded_key(3))
    put_os_env(@dedicated <> "_PREVIOUS", encoded_key(4))

    assert {:ok, keys} = Keyring.resolve(ns())

    assert [
             {"GBV1." <> kid3, :active, :dedicated_env},
             {"GBV1." <> kid4, :decrypt_only, :dedicated_env},
             {_derived, :decrypt_only, :derived}
           ] = summary(keys)

    assert kid3 == kid(key(3))
    assert kid4 == kid(key(4))
  end

  test "a previous variable without a current one is ignored" do
    put_os_env(@dedicated <> "_PREVIOUS", encoded_key(4))
    assert Keyring.resolve(ns()) == {:ok, []}
  end

  test "with every source present, the earliest supplies the active key" do
    put_vault_config(
      namespaces: %{
        @id => [
          ciphers: [
            default: {AESGCM, key: key(10)},
            previous: {StubCipher, tag: "STUB.OLD", key: key(11)}
          ]
        ]
      }
    )

    put_os_env(@dedicated, encoded_key(12))
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(14))
    put_os_env(@envelope, Base.encode64(FakeKMS.wrap(key(15))))

    namespace = ns(key_source: {Envelope, env: @envelope, kms: FakeKMS})

    assert {:ok, keys} = Keyring.resolve(namespace)

    derived = hkdf_one_block(key(14), "goodbase.vault.v1", @id <> "|enc")

    assert summary(keys) == [
             {"GBV1." <> kid(key(10)), :active, :config},
             {"STUB.OLD", :decrypt_only, :config},
             {"GBV1." <> kid(key(12)), :decrypt_only, :dedicated_env},
             {"GBV1." <> kid(derived), :decrypt_only, :derived},
             {"GBV1." <> kid(key(15)), :decrypt_only, Envelope}
           ]

    assert {AESGCM, opts} = hd(keys).cipher
    assert opts[:namespace] == @id
    assert Enum.at(keys, 1).id == kid(key(11))
  end

  test "an optional app's ciphers survive a user namespaces map, and the user's entry wins" do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_vault_ciphers,
      webhooks: %{
        @id => [ciphers: [default: {AESGCM, key: key(40)}]],
        "test.other" => [ciphers: [default: {AESGCM, key: key(41)}]]
      }
    )

    put_vault_config(namespaces: %{"test.mine" => [ciphers: [default: {AESGCM, key: key(42)}]]})

    assert {:ok, [%Key{id: id, source: :config}]} = Keyring.resolve(ns())
    assert id == kid(key(40))

    put_vault_config(namespaces: %{@id => [ciphers: [default: {AESGCM, key: key(42)}]]})

    assert {:ok, [%Key{id: id}]} = Keyring.resolve(ns())
    assert id == kid(key(42))
  end

  test "the envelope source unwraps its current and previous keys" do
    put_os_env(@envelope, Base.encode64(FakeKMS.wrap(key(20))))
    put_os_env(@envelope <> "_PREVIOUS", Base.encode64(FakeKMS.wrap(key(21))))

    assert {:ok, keys} =
             Keyring.resolve(
               ns(key: :dedicated, key_source: {Envelope, env: @envelope, kms: FakeKMS})
             )

    assert summary(keys) == [
             {"GBV1." <> kid(key(20)), :active, Envelope},
             {"GBV1." <> kid(key(21)), :decrypt_only, Envelope}
           ]
  end

  test "an envelope unwrap failure is a problem without the wrapped value" do
    wrapped = Base.encode64("fail")
    put_os_env(@envelope, wrapped)

    assert {:error, [problem]} =
             Keyring.resolve(ns(key_source: {Envelope, env: @envelope, kms: FakeKMS}))

    assert problem =~ inspect(@id)
    assert problem =~ @envelope
    assert problem =~ "FakeKMS"
    refute problem =~ wrapped
    refute problem =~ "fail\""
  end

  test "malformed keys are collected together and never shown" do
    bad = Base.encode64("too short but secret")
    put_os_env(@dedicated, bad)
    put_os_env("GOODBASE_VAULT_KEY", "not base64 secret-root-key!")

    assert {:error, problems} = Keyring.resolve(ns())
    assert length(problems) == 2

    for {problem, env} <- Enum.zip(problems, [@dedicated, "GOODBASE_VAULT_KEY"]) do
      assert problem =~ inspect(@id)
      assert problem =~ env
      refute problem =~ bad
      refute problem =~ "not base64"
    end
  end

  test "two different keys with one tag are a problem; identical ones collapse" do
    cipher = {StubCipher, tag: "STUB.V1", key: key(1)}
    put_vault_config(namespaces: %{@id => [ciphers: [default: cipher, previous: cipher]]})
    assert {:ok, [%Key{tag: "STUB.V1", source: :config}]} = Keyring.resolve(ns())

    other = {StubCipher, tag: "STUB.V1", key: key(2)}
    put_vault_config(namespaces: %{@id => [ciphers: [default: cipher, previous: other]]})

    assert {:error, [problem]} = Keyring.resolve(ns())
    assert problem =~ ~s("STUB.V1")
    assert problem =~ inspect(@id)
  end

  test "a cipher module without the GoodBase.Vault.Cipher callbacks is a problem" do
    put_vault_config(namespaces: %{@id => [ciphers: [default: {NotACipher, tag: "NOPE"}]]})

    assert {:error, [problem]} = Keyring.resolve(ns())
    assert problem =~ "NotACipher"
    assert problem =~ "decrypt/2"
  end

  test "a config cipher without a key uses its tag as its id" do
    put_vault_config(namespaces: %{@id => [ciphers: [default: {StubCipher, tag: "STUB.1"}]]})

    assert {:ok, [%Key{id: "STUB.1", tag: "STUB.1"}]} = Keyring.resolve(ns())
  end

  test "custom key source errors and active keys" do
    assert {:error, [problem]} =
             Keyring.resolve(ns(key_source: {FailingSource, result: {:error, "vault offline"}}))

    assert problem =~ "FailingSource: vault offline"

    custom = Keyring.aes_key(@id, key(30), :active, FailingSource)
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))

    assert {:ok, [_derived, %Key{state: :decrypt_only, source: FailingSource}]} =
             Keyring.resolve(ns(key_source: {FailingSource, result: {:ok, [custom]}}))

    assert {:ok, [%Key{state: :active, source: FailingSource}]} =
             Keyring.resolve(
               ns(key: :dedicated, key_source: {FailingSource, result: {:ok, [custom]}})
             )
  end
end
