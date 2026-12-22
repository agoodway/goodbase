defmodule GoodBase.Vault.ServerTest do
  use GoodBase.VaultCase, async: false

  import ExUnit.CaptureLog

  alias GoodBase.Vault.{BootError, NoKeyError, Server}

  setup tags do
    GoodBase.DataCase.setup_sandbox(tags)
    put_os_env("GOODBASE_VAULT_KEY", nil)
    put_os_env("GOODBASE_VAULT_KEY_PREVIOUS", nil)
    put_os_env("GOODBASE_OFFLINE_PLAN", nil)
    :ok
  end

  test "a required namespace without a key fails boot, listing every problem and naming the env vars" do
    declare([
      [id: "acme.tokens", required: :always],
      [id: "acme.secrets", required: {__MODULE__, :yes}, legacy_env: {"ACME_KEY", "ACME_KEY_OLD"}]
    ])

    error = assert_raise BootError, &load_vault!/0

    assert [secrets, tokens] = error.problems
    assert secrets =~ ~s("acme.secrets" is required but has no key)
    assert secrets =~ "GOODBASE_VAULT_KEY or ACME_KEY"
    assert tokens =~ ~s("acme.tokens" is required but has no key; set GOODBASE_VAULT_KEY)
    assert Exception.message(error) =~ "acme.secrets"
    assert Exception.message(error) =~ "acme.tokens"
  end

  test "a dedicated namespace does not accept a key derived from GOODBASE_VAULT_KEY" do
    put_os_env("GOODBASE_VAULT_KEY_ACME__APPROVALS", nil)
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))
    declare([[id: "acme.approvals", required: :always, key: :dedicated]])

    error = assert_raise BootError, &load_vault!/0
    assert [problem] = error.problems
    assert problem =~ "set GOODBASE_VAULT_KEY_ACME__APPROVALS"

    put_os_env("GOODBASE_VAULT_KEY_ACME__APPROVALS", encoded_key(2))
    assert :ok = load_vault!()
    assert Vault.status("acme.approvals").required
  end

  test "a namespace that is not required boots without a key and refuses to encrypt" do
    declare([[id: "acme.optional", required: {__MODULE__, :no}]])
    assert :ok = load_vault!()

    assert "acme.optional" in Vault.namespaces()
    assert {:ok, %{keys: [], active: nil, by_tag: by_tag}} = Server.fetch("acme.optional")
    assert by_tag == %{}

    assert Vault.status("acme.optional") ==
             %{namespace: "acme.optional", active: nil, keys: [], required: false}

    assert {:error, %NoKeyError{reason: :no_key}} = Vault.encrypt("acme.optional", "x")
  end

  test "the offline plan boots without required keys" do
    put_os_env("GOODBASE_OFFLINE_PLAN", "1")
    declare([[id: "acme.tokens", required: :always]])

    assert :ok = load_vault!()
    assert {:ok, %{active: nil}} = Server.fetch("acme.tokens")
  end

  test "a failed reload keeps the published keyrings, and a namespace that goes away is erased" do
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))
    declare([[id: "acme.secrets"]])
    load_vault!()
    assert {:ok, %{active: %{}}} = Server.fetch("acme.secrets")

    declare([[id: "acme.secrets"], [id: "acme.tokens", required: :always, key: :dedicated]])
    assert_raise BootError, &load_vault!/0
    assert {:ok, %{active: %{}}} = Server.fetch("acme.secrets")
    assert Server.fetch("acme.tokens") == :error

    declare([[id: "acme.other"]])
    load_vault!()
    assert Server.fetch("acme.secrets") == :error
    refute "acme.secrets" in Vault.namespaces()
  end

  test "reload emits a boot event with the namespace count" do
    declare([[id: "acme.one"], [id: "acme.two"]])
    ref = :telemetry_test.attach_event_handlers(self(), [[:goodbase, :vault, :boot]])

    load_vault!()

    assert_received {[:goodbase, :vault, :boot], ^ref, %{namespaces: count}, %{}}
    assert count == length(Vault.namespaces())
    assert count >= 2
  end

  test "boot errors and logs never contain key material" do
    secret = "not-a-key-but-secret-" <> Base.encode64(:crypto.strong_rand_bytes(12))
    put_os_env("GOODBASE_VAULT_KEY", secret)
    declare([[id: "acme.secrets", required: :always]])

    log =
      capture_log(fn ->
        error = assert_raise BootError, &load_vault!/0
        message = Exception.message(error)
        assert message =~ "GOODBASE_VAULT_KEY"
        refute message =~ secret
      end)

    refute log =~ secret

    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))
    load_vault!()
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(2))

    log =
      capture_log(fn ->
        error = assert_raise BootError, &load_vault!/0
        message = Exception.message(error)

        for n <- [1, 2] do
          refute message =~ encoded_key(n)
          refute String.contains?(message, key(n))
          refute message =~ Base.encode16(key(n), case: :lower)
        end
      end)

    for n <- [1, 2], do: refute(log =~ encoded_key(n))
  end

  def yes, do: true
  def no, do: false
end
