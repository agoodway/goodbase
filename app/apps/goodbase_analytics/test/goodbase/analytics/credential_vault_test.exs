defmodule GoodBase.Analytics.CredentialVaultTest do
  use GoodBase.VaultCase, async: false

  import Ecto.Query

  alias GoodAnalytics.Connectors.Settings, as: Connectors
  alias GoodAnalytics.Settings.Setting
  alias GoodBase.Repo
  alias GoodBase.Vault.{Ciphers.AESGCM, Reencrypt, Tag}

  @ns "analytics.connector_credentials"

  setup tags do
    GoodBase.DataCase.setup_sandbox(tags)
    put_os_env("GOODBASE_VAULT_KEY", nil)
    put_os_env("GOODBASE_VAULT_KEY_PREVIOUS", nil)
    # Boot recorded the test config's key; these tests start from their own.
    Repo.query!("DELETE FROM vault_key_checks WHERE namespace = $1", [@ns])
    %{workspace: Ecto.UUID.generate()}
  end

  defp keys(ns) do
    ciphers = for {label, n} <- ns, do: {label, {AESGCM, key: key(n)}}
    put_vault_config(namespaces: %{@ns => [ciphers: ciphers]})
    load_vault!()
  end

  defp stored(workspace) do
    Repo.one!(
      from(s in Setting,
        where: s.workspace_id == ^workspace and s.key == "connector.stripe.credential.api_key",
        select: s.value["_v"]
      ),
      prefix: GoodAnalytics.schema_name()
    )
    |> Base.decode64!()
  end

  test "credentials are stored as vault ciphertext and read back", %{workspace: ws} do
    keys(default: 1)
    {:ok, _} = Connectors.put_credential(ws, "stripe", "api_key", "sk_live_secret")

    ciphertext = stored(ws)
    refute ciphertext =~ "sk_live_secret"
    assert {:ok, "GBV1." <> _, _} = Tag.unwrap(ciphertext)
    assert Connectors.get_credential(ws, "stripe", "api_key") == "sk_live_secret"
  end

  test "without a key nothing is stored", %{workspace: ws} do
    keys([])

    assert_raise RuntimeError, ~r/NoKeyError.*no_key/, fn ->
      Connectors.put_credential(ws, "stripe", "api_key", "sk_live_secret")
    end

    assert Connectors.get_credential(ws, "stripe", "api_key") == nil
  end

  test "re-encryption moves credentials to the new key", %{workspace: ws} do
    keys(default: 1)
    {:ok, _} = Connectors.put_credential(ws, "stripe", "api_key", "sk_live_secret")
    {:ok, _} = Connectors.put_config(ws, "stripe", "account", "acct_1")
    old = stored(ws)

    keys(default: 2, previous: 1)
    assert {:ok, %{@ns => 1}} = Reencrypt.run(@ns)
    assert {:ok, %{@ns => 0}} = Reencrypt.run(@ns)
    refute stored(ws) == old

    keys(default: 2)
    assert Connectors.get_credential(ws, "stripe", "api_key") == "sk_live_secret"
    assert Connectors.get_config(ws, "stripe", "account") == "acct_1"
  end
end
