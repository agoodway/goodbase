defmodule GoodBase.Webhooks.VaultTest do
  # Changes the vault's config, OS env vars and the permission catalog.
  use GoodBase.VaultCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.InboundWebhooksFixtures
  import GoodBase.WebhooksFixtures

  alias GoodBase.Repo
  alias GoodBase.Vault.{BootError, Reencrypt}
  alias GoodBase.Vault.Ciphers.AESGCM
  alias GoodBase.Webhooks.Endpoint
  alias GoodBase.Webhooks.Inbound.Endpoint, as: InboundEndpoint

  @ns "webhooks.signing_secrets"

  setup tags do
    GoodBase.DataCase.setup_sandbox(tags)
    put_os_env("GOODBASE_VAULT_KEY", nil)
    put_os_env("GOODBASE_VAULT_KEY_PREVIOUS", nil)
    put_os_env("GOODBASE_VAULT_KEY_WEBHOOKS__SIGNING_SECRETS", nil)
    put_os_env("GOODBASE_VAULT_KEY_WEBHOOKS__SIGNING_SECRETS_PREVIOUS", nil)
    put_os_env("GOODBASE_OFFLINE_PLAN", nil)
    :ok
  end

  defp webhooks_off do
    config = Application.get_env(:goodbase, GoodBase.Authorization)

    features =
      config[:features] -- [GoodBase.Webhooks.Permissions, GoodBase.Webhooks.Inbound.Permissions]

    GoodBase.TestEnv.put_env_on_exit(
      :goodbase,
      GoodBase.Authorization,
      Keyword.put(config, :features, features)
    )

    GoodBase.TestEnv.put_env_on_exit(:goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: [])
  end

  defp raw(table, id) do
    %{rows: [[secret]]} =
      Repo.query!("SELECT secret FROM #{table} WHERE id = $1", [Ecto.UUID.dump!(id)])

    secret
  end

  test "with webhooks on and no key, the vault refuses to boot and names GOODBASE_VAULT_KEY" do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_vault_ciphers, [])

    error = assert_raise BootError, &load_vault!/0

    assert [problem] = error.problems
    assert problem =~ ~s("webhooks.signing_secrets" is required but has no key)
    assert problem =~ "GOODBASE_VAULT_KEY"
  end

  test "with webhooks off, the vault boots without a key and the namespace is not required" do
    webhooks_off()
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_vault_ciphers, [])

    assert :ok = load_vault!()
    assert %{active: nil, keys: [], required: false} = Vault.status(@ns)
  end

  test "endpoint secrets round-trip through the database and are not stored in plain text" do
    endpoint = endpoint_fixture(account_fixture())
    inbound = inbound_endpoint_fixture()

    assert Repo.get!(Endpoint, endpoint.id).secret == endpoint.secret
    assert Repo.get!(InboundEndpoint, inbound.id).secret == inbound.secret
    refute inspect(Repo.get!(Endpoint, endpoint.id)) =~ endpoint.secret
    refute inspect(Repo.get!(InboundEndpoint, inbound.id)) =~ inbound.secret

    for {table, id, secret} <- [
          {"webhook_endpoints", endpoint.id, endpoint.secret},
          {"inbound_webhook_endpoints", inbound.id, inbound.secret}
        ] do
      stored = raw(table, id)
      refute String.contains?(stored, secret)
      assert Vault.decrypt!(@ns, stored) == secret
    end
  end

  test "re-encryption moves every endpoint secret onto a rotated key" do
    old = Vault.status(@ns).active

    endpoint =
      account_fixture()
      |> endpoint_fixture()
      |> Ecto.Changeset.change(previous_secret: "whsec_previous")
      |> Repo.update!()

    inbound = inbound_endpoint_fixture(previous_secret: "whin_previous")

    [default: old_cipher] =
      Application.get_env(:goodbase, :extra_vault_ciphers)[:webhooks][@ns][:ciphers]

    put_vault_config(
      namespaces: %{
        @ns => [ciphers: [default: {AESGCM, key: key(:rotated)}, previous: old_cipher]]
      }
    )

    load_vault!()
    new = Vault.status(@ns).active
    assert new != old

    assert Reencrypt.status(@ns) == %{@ns => %{old => 4}}
    assert Reencrypt.run(@ns) == {:ok, %{@ns => 4}}
    assert Reencrypt.status(@ns) == %{@ns => %{new => 4}}
    assert Reencrypt.run(@ns) == {:ok, %{@ns => 0}}

    assert %{secret: secret, previous_secret: "whsec_previous"} = Repo.get!(Endpoint, endpoint.id)
    assert secret == endpoint.secret

    assert %{secret: secret, previous_secret: "whin_previous"} =
             Repo.get!(InboundEndpoint, inbound.id)

    assert secret == inbound.secret
  end
end
