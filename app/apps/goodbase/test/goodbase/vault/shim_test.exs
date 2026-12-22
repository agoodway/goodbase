defmodule GoodBase.Vault.ShimTest do
  use GoodBase.VaultCase, async: false

  alias GoodBase.Vault.{DecryptError, NoKeyError}

  @namespace "shim.test"

  # The key and tag `GoodBase.Webhooks.Vault` uses in test, written by a
  # plain Cloak AES-GCM cipher.
  @legacy_cipher {Cloak.Ciphers.AES.GCM,
                  tag: "AES.GCM.V1",
                  key: Base.decode64!("EtkvCoSLNom8Xk8J23RPEbdbctvwkMrLv44dkwXZLWM="),
                  iv_length: 12}

  defmodule TestVault do
    use GoodBase.Vault.Shim, namespace: "shim.test"
  end

  defmodule LegacyVault do
    use GoodBase.Vault.Shim, namespace: "shim.legacy"
  end

  defmodule UndeclaredVault do
    use GoodBase.Vault.Shim, namespace: "shim.undeclared"
  end

  setup tags do
    GoodBase.DataCase.setup_sandbox(tags)
    declare([[id: @namespace], [id: "shim.legacy"]])
    {env, _previous} = Namespace.dedicated_env(@namespace)
    put_os_env(env, encoded_key(1))
    put_vault_config(namespaces: %{"shim.legacy" => [ciphers: [default: @legacy_cipher]]})
    load_vault!()
    :ok
  end

  test "round-trips through the namespace in Cloak's return shapes" do
    assert {:ok, ciphertext} = TestVault.encrypt("whsec_plain")
    refute ciphertext =~ "whsec_plain"
    assert TestVault.decrypt(ciphertext) == {:ok, "whsec_plain"}
    assert Vault.decrypt(@namespace, ciphertext) == {:ok, "whsec_plain"}

    assert TestVault.encrypt!("whsec_bang") |> TestVault.decrypt!() == "whsec_bang"
  end

  test "the label variants encrypt with the active key" do
    assert {:ok, ciphertext} = TestVault.encrypt("labelled", :default)
    assert TestVault.decrypt!(ciphertext) == "labelled"
    assert TestVault.encrypt!("labelled", :other) |> TestVault.decrypt!() == "labelled"
  end

  test "errors are {:error, exception}, and the bang variants raise them" do
    assert {:error, %DecryptError{namespace: @namespace}} = TestVault.decrypt("not a ciphertext")
    assert_raise DecryptError, fn -> TestVault.decrypt!("not a ciphertext") end

    assert {:error, %NoKeyError{reason: :undeclared}} = UndeclaredVault.encrypt("x")
    assert {:error, %NoKeyError{}} = UndeclaredVault.encrypt("x", :default)
    assert_raise NoKeyError, fn -> UndeclaredVault.encrypt!("x") end
    assert_raise NoKeyError, fn -> UndeclaredVault.encrypt!("x", :default) end
  end

  test "a value a legacy Cloak vault wrote decrypts through the shim" do
    {:ok, ciphertext} = Cloak.Vault.encrypt([ciphers: [default: @legacy_cipher]], "whsec_legacy")

    assert LegacyVault.decrypt(ciphertext) == {:ok, "whsec_legacy"}
    assert LegacyVault.decrypt!(ciphertext) == "whsec_legacy"
  end

  test "json_library/0 is Jason" do
    assert TestVault.json_library() == Jason
  end

  test "a supervisor can list it, and it starts no process" do
    assert TestVault.start_link() == :ignore
    assert {:ok, :undefined} = start_supervised(TestVault)
    assert Process.whereis(TestVault) == nil
  end

  test "an invalid namespace fails to compile" do
    for namespace <- ["Bad Namespace", "single", nil] do
      assert_raise ArgumentError, ~r/namespace/, fn ->
        Code.compile_quoted(
          quote do
            defmodule GoodBase.Vault.ShimTest.Invalid do
              use GoodBase.Vault.Shim, namespace: unquote(namespace)
            end
          end
        )
      end
    end
  end
end
