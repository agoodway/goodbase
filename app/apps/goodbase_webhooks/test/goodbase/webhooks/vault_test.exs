defmodule GoodBase.Webhooks.VaultTest do
  # Changes the process environment and the permission catalog.
  use ExUnit.Case, async: false

  alias GoodBase.Webhooks.Vault

  @env "WEBHOOKS_CLOAK_KEY"
  @previous "WEBHOOKS_CLOAK_KEY_PREVIOUS"

  setup do
    for name <- [@env, @previous] do
      original = System.get_env(name)
      System.delete_env(name)

      on_exit(fn ->
        if original, do: System.put_env(name, original), else: System.delete_env(name)
      end)
    end

    :ok
  end

  defp webhooks_off do
    outbound_off()
    inbound_off()
  end

  defp outbound_off do
    config = Application.get_env(:goodbase, GoodBase.Authorization)
    on_exit(fn -> Application.put_env(:goodbase, GoodBase.Authorization, config) end)
    features = List.delete(config[:features], GoodBase.Webhooks.Permissions)

    Application.put_env(
      :goodbase,
      GoodBase.Authorization,
      Keyword.put(config, :features, features)
    )
  end

  defp inbound_off do
    prev = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
    auth_config = Application.get_env(:goodbase, GoodBase.Authorization)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
        val -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, val)
      end

      Application.put_env(:goodbase, GoodBase.Authorization, auth_config)
    end)

    features = List.delete(auth_config[:features], GoodBase.Webhooks.Inbound.Permissions)

    Application.put_env(
      :goodbase,
      GoodBase.Authorization,
      Keyword.put(auth_config, :features, features)
    )

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: [])
  end

  test "configured ciphers win over the variable" do
    System.put_env(@env, Base.encode64(:crypto.strong_rand_bytes(32)))
    configured = [ciphers: [default: {Cloak.Ciphers.AES.GCM, tag: "X", key: "k"}]]

    assert Vault.init(configured) == {:ok, configured}
  end

  test "configured ciphers win even over a malformed variable" do
    System.put_env(@env, "not base64!")
    configured = [ciphers: [default: {Cloak.Ciphers.AES.GCM, tag: "X", key: "k"}]]

    assert Vault.init(configured) == {:ok, configured}
  end

  test "a value stored before an upgrade still decrypts" do
    # The tag is stored with every value, so it is written out here.
    key = String.duplicate("k", 32)
    stored_by = {Cloak.Ciphers.AES.GCM, tag: "AES.GCM.5e318f8c", key: key, iv_length: 12}
    {:ok, stored} = Cloak.Vault.encrypt([ciphers: [default: stored_by]], "whsec_stored")

    System.put_env(@env, Base.encode64(key))
    {:ok, config} = Vault.init(otp_app: :goodbase_webhooks)

    assert config[:ciphers] == [default: stored_by]
    assert Cloak.Vault.decrypt(config, stored) == {:ok, "whsec_stored"}
  end

  test "without configured ciphers the key comes from the variable" do
    key = :crypto.strong_rand_bytes(32)
    System.put_env(@env, " " <> Base.encode64(key) <> "\n")

    assert {:ok, config} = Vault.init(otp_app: :goodbase_webhooks)
    assert [default: {Cloak.Ciphers.AES.GCM, opts}] = config[:ciphers]
    assert opts[:key] == key
  end

  test "during a rotation, data under the previous key still decrypts" do
    old_key = Base.encode64(:crypto.strong_rand_bytes(32))
    new_key = Base.encode64(:crypto.strong_rand_bytes(32))

    System.put_env(@env, old_key)
    {:ok, before} = Vault.init([])
    {:ok, old_ciphertext} = Cloak.Vault.encrypt(before, "whsec_old")

    System.put_env(@env, new_key)
    System.put_env(@previous, old_key)
    {:ok, rotating} = Vault.init([])

    [default: {_, new_opts}, previous: {_, old_opts}] = rotating[:ciphers]
    assert new_opts[:tag] != old_opts[:tag]
    assert Cloak.Vault.decrypt(rotating, old_ciphertext) == {:ok, "whsec_old"}

    {:ok, new_ciphertext} = Cloak.Vault.encrypt(rotating, "whsec_new")
    after_rotation = [ciphers: [default: rotating[:ciphers][:default]]]
    assert Cloak.Vault.decrypt(after_rotation, new_ciphertext) == {:ok, "whsec_new"}
  end

  test "with webhooks on, a missing or empty key stops the vault from starting" do
    assert_raise RuntimeError, ~r/WEBHOOKS_CLOAK_KEY is not set/, fn -> Vault.init([]) end

    System.put_env(@env, "")
    assert_raise RuntimeError, ~r/WEBHOOKS_CLOAK_KEY is not set/, fn -> Vault.init([]) end
  end

  test "with only inbound webhooks on, a missing key still stops the vault from starting" do
    outbound_off()
    assert_raise RuntimeError, ~r/WEBHOOKS_CLOAK_KEY is not set/, fn -> Vault.init([]) end
  end

  test "with only inbound permissions on (and no handlers), a missing key stops the vault" do
    outbound_off()
    prev = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
        val -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, val)
      end
    end)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: [])
    assert_raise RuntimeError, ~r/WEBHOOKS_CLOAK_KEY is not set/, fn -> Vault.init([]) end
  end

  test "with webhooks off, the vault starts without a key" do
    webhooks_off()

    assert {:ok, config} = Vault.init(otp_app: :goodbase_webhooks)
    refute config[:ciphers]
  end

  test "a key that is not base64 of 32 bytes is refused, even with webhooks off" do
    webhooks_off()

    for bad <- ["not base64!", Base.encode64(:crypto.strong_rand_bytes(16))] do
      System.put_env(@env, bad)

      assert_raise RuntimeError, ~r/^WEBHOOKS_CLOAK_KEY must be a base64-encoded/, fn ->
        Vault.init([])
      end
    end

    System.put_env(@env, Base.encode64(:crypto.strong_rand_bytes(32)))
    System.put_env(@previous, "not base64!")

    assert_raise RuntimeError, ~r/^WEBHOOKS_CLOAK_KEY_PREVIOUS must be/, fn ->
      Vault.init([])
    end
  end
end
