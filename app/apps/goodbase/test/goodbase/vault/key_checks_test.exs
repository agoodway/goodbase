defmodule GoodBase.Vault.KeyChecksTest do
  use GoodBase.VaultCase, async: false

  alias GoodBase.Repo
  alias GoodBase.Vault.{BootError, KeyChecks, NoKeyError, Server}

  setup tags do
    GoodBase.DataCase.setup_sandbox(tags)
    put_os_env("GOODBASE_VAULT_KEY", nil)
    put_os_env("GOODBASE_VAULT_KEY_PREVIOUS", nil)
    put_os_env("GOODBASE_OFFLINE_PLAN", nil)
    declare([[id: "acme.secrets"]])
    :ok
  end

  defp rows(namespace) do
    Repo.query!(
      ~s[SELECT key_id, "check" FROM vault_key_checks WHERE namespace = $1 ORDER BY key_id],
      [namespace]
    ).rows
  end

  defp active_id, do: Vault.status("acme.secrets").active

  test "the first boot with a key records it, and a wrong but valid key fails until accepted" do
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))
    load_vault!()
    first = active_id()
    assert [[^first, check]] = rows("acme.secrets")
    refute check =~ "goodbase.vault.check.v1"
    ciphertext = Vault.encrypt!("acme.secrets", "hello")

    put_os_env("GOODBASE_VAULT_KEY", encoded_key(2))
    error = assert_raise BootError, &load_vault!/0

    assert error.problems == [
             ~s(vault namespace "acme.secrets" has data written by a key that is not configured; ) <>
               "restore that key, or run mix goodbase.vault.accept_key acme.secrets"
           ]

    assert active_id() == first
    assert Vault.decrypt!("acme.secrets", ciphertext) == "hello"
    assert [[^first, _check]] = rows("acme.secrets")

    assert :ok = KeyChecks.accept!("acme.secrets")
    assert :ok = load_vault!()
    assert active_id() != first
    assert length(rows("acme.secrets")) == 2
  end

  test "rotating keeps the previous key's row and records the new key" do
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))
    load_vault!()
    first = active_id()

    put_os_env("GOODBASE_VAULT_KEY", encoded_key(2))
    put_os_env("GOODBASE_VAULT_KEY_PREVIOUS", encoded_key(1))
    assert :ok = load_vault!()

    second = active_id()
    assert Enum.sort([first, second]) == Enum.map(rows("acme.secrets"), &hd/1)

    put_os_env("GOODBASE_VAULT_KEY_PREVIOUS", nil)
    assert :ok = load_vault!()
  end

  test "a row from a configured key ID that does not decrypt is a problem" do
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))
    load_vault!()
    id = active_id()

    Repo.query!(~s[UPDATE vault_key_checks SET "check" = $1 WHERE namespace = $2], [
      "garbage",
      "acme.secrets"
    ])

    error = assert_raise BootError, &load_vault!/0
    assert [problem] = error.problems
    assert problem =~ "the configured key #{id} is not the key that wrote"
  end

  test "a database error retries, then fails boot instead of skipping the check" do
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))
    put_vault_config(key_check_retry_ms: [0, 0])
    Repo.query!(~s[ALTER TABLE vault_key_checks RENAME COLUMN "check" TO check_renamed])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        error = assert_raise BootError, &load_vault!/0
        assert [problem] = error.problems
        assert problem =~ "vault key checks could not read the database (Postgrex.Error"
        assert problem =~ "GOODBASE_OFFLINE_PLAN=1"
      end)

    assert length(Regex.scan(~r/retrying in 0 ms/, log)) == 2
  end

  test "the offline plan skips key checks" do
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(1))
    load_vault!()
    put_os_env("GOODBASE_VAULT_KEY", encoded_key(2))
    put_os_env("GOODBASE_OFFLINE_PLAN", "1")

    assert :ok = load_vault!()
    assert length(rows("acme.secrets")) == 1
  end

  test "accept! refuses an undeclared namespace or one without a key" do
    assert_raise NoKeyError, ~r/not declared/, fn -> KeyChecks.accept!("acme.missing") end
    assert_raise NoKeyError, ~r/has no key/, fn -> KeyChecks.accept!("acme.secrets") end
  end

  test "namespaces without keys touch nothing" do
    assert :ok = load_vault!()
    assert rows("acme.secrets") == []
    assert {:ok, %{keys: []}} = Server.fetch("acme.secrets")
  end
end
