defmodule GoodBase.Oauth.ProvisioningTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.MCPEnv, only: [put_mcp_env: 1]
  import GoodBase.OauthHelpers

  alias Boruta.Ecto.Client
  alias GoodBase.Oauth
  alias GoodBase.Oauth.Consent
  alias GoodBase.Oauth.Provisioning
  alias GoodBase.Oauth.Registration
  alias GoodBase.Oauth.TokenResource
  alias GoodBase.Release
  alias GoodBase.Repo

  setup do
    _ = Oauth.ensure_local_client!()
    :ok
  end

  test "provision/0 is idempotent" do
    assert :ok = Provisioning.provision()
    assert :ok = Provisioning.provision()

    assert Repo.aggregate(
             from(s in "oauth_scopes", where: s.name in ["mcp:read", "mcp:write"]),
             :count
           ) == 2
  end

  test "provisioning does not create an mcp:admin scope" do
    assert :ok = Provisioning.provision()
    refute Repo.exists?(from s in "oauth_scopes", where: s.name == "mcp:admin")
  end

  test "provisioning is idempotent and does not overwrite the local client" do
    {:ok, first} = Provisioning.ensure_local_client()
    {:ok, second} = Provisioning.ensure_local_client()
    assert first.id == second.id
    assert Repo.get!(Client, first.id).name == first.name
  end

  test "unused DCR clients expire; used clients are retained" do
    {:ok, unused} =
      Oauth.register_dynamic_client(%{"redirect_uris" => ["http://127.0.0.1/unused"]})

    {:ok, used} =
      Oauth.register_dynamic_client(%{"redirect_uris" => ["http://127.0.0.1/used"]})

    {:ok, token_used} =
      Oauth.register_dynamic_client(%{"redirect_uris" => ["http://127.0.0.1/token-used"]})

    user = user_fixture()
    Consent.grant!(user, used.id, ["mcp:read"], "http://localhost:4002/accounts/acme/mcp", :dcr)
    insert_token(token_used.id, "keep-#{System.unique_integer([:positive])}")

    past = DateTime.add(DateTime.utc_now(:second), -2_000_000, :second)

    for client <- [unused, used, token_used] do
      client
      |> Ecto.Changeset.change(%{inserted_at: past, updated_at: past})
      |> Repo.update!()
    end

    assert Registration.prune_unused() >= 1
    refute Repo.get(Client, unused.id)
    assert Repo.get(Client, used.id)
    assert Repo.get(Client, token_used.id)
  end

  test "Boruta 2.3.8 client trust fields exist" do
    {:ok, %{columns: columns}} = Repo.query("SELECT * FROM oauth_clients LIMIT 0")
    assert "trusted_authorities" in columns
    assert "trusted_hosts" in columns
  end

  test "resource-binding migration source does not delete credentials" do
    source = File.read!(resource_binding_migration_path())
    refute source =~ "DELETE FROM oauth_tokens"
    refute source =~ "DELETE FROM oauth_consents"
  end

  test "provisioning does not overwrite a conflicting local client" do
    {:ok, client} = Provisioning.ensure_local_client()

    client
    |> Ecto.Changeset.change(%{redirect_uris: ["http://127.0.0.1/other"]})
    |> Repo.update!()

    assert {:error, message} = Provisioning.provision()
    assert message =~ "not overwriting"
    assert Repo.get!(Client, client.id).redirect_uris == ["http://127.0.0.1/other"]
  end

  test "Release.provision_oauth raises on a managed client conflict" do
    {:ok, client} = Provisioning.ensure_local_client()

    client
    |> Ecto.Changeset.change(%{redirect_uris: ["http://127.0.0.1/other"]})
    |> Repo.update!()

    assert_raise RuntimeError, ~r/not overwriting/, fn ->
      Release.provision_oauth()
    end

    assert Repo.get!(Client, client.id).redirect_uris == ["http://127.0.0.1/other"]
  end

  test "Release.provision_oauth is idempotent when metadata matches" do
    assert :ok = Release.provision_oauth()
    assert :ok = Release.provision_oauth()
  end

  test "release migrate source invokes OAuth provisioning after migrations" do
    source = File.read!(Path.expand("../../../lib/goodbase/release.ex", __DIR__))
    assert source =~ "provision_oauth()"
  end

  describe "with the MCP feature disabled" do
    setup do
      # Start from an empty table so inserts are visible.
      Repo.delete_all(from s in "oauth_scopes", where: s.name in ["mcp:read", "mcp:write"])
      Repo.delete_all(Client)
      put_mcp_env(enabled: false)
      :ok
    end

    test "provision/0 returns :ok and inserts no scopes or clients" do
      put_oauth_env(provision_local_client: true)

      assert :ok = Provisioning.provision()

      assert Repo.aggregate(
               from(s in "oauth_scopes", where: s.name in ["mcp:read", "mcp:write"]),
               :count
             ) == 0

      assert Repo.aggregate(Client, :count) == 0
    end

    test "provision/0 returns :ok for an https issuer without introspection credentials" do
      put_oauth_env(
        issuer: "https://app.example.com",
        introspection_client_id: nil,
        introspection_client_secret: nil
      )

      assert :ok = Provisioning.provision()
      assert Repo.aggregate(Client, :count) == 0
    end
  end

  describe "the introspection client requirement" do
    test "required, an https issuer without the credentials is an error" do
      put_oauth_env(
        require_introspection_client: true,
        issuer: "https://app.example.com",
        introspection_client_id: nil,
        introspection_client_secret: nil
      )

      assert {:error, message} = Provisioning.provision()
      assert message =~ "OAUTH_INTROSPECTION_CLIENT_ID"
    end

    test "required, an https issuer with only the id is an error" do
      put_oauth_env(
        require_introspection_client: true,
        issuer: "https://app.example.com",
        introspection_client_id: Ecto.UUID.generate(),
        introspection_client_secret: nil
      )

      assert {:error, message} = Provisioning.provision()
      assert message =~ "OAUTH_INTROSPECTION_CLIENT_SECRET"
    end

    test "required, an http issuer without the credentials provisions" do
      put_oauth_env(
        require_introspection_client: true,
        issuer: "http://localhost:4002",
        introspection_client_id: nil,
        introspection_client_secret: nil
      )

      assert :ok = Provisioning.provision()
    end

    test "not required (dev), an https issuer without the credentials provisions" do
      put_oauth_env(
        require_introspection_client: false,
        issuer: "https://dev.example.com",
        introspection_client_id: nil,
        introspection_client_secret: nil
      )

      assert :ok = Provisioning.provision()
    end

    test "the flag defaults to off" do
      put_oauth_env(
        issuer: "https://dev.example.com",
        introspection_client_id: nil,
        introspection_client_secret: nil
      )

      config = Application.get_env(:goodbase, GoodBase.Oauth)

      Application.put_env(
        :goodbase,
        GoodBase.Oauth,
        Keyword.delete(config, :require_introspection_client)
      )

      assert :ok = Provisioning.provision()
    end

    test "a client id that is not a UUID is a clear error" do
      put_oauth_env(
        issuer: "https://app.example.com",
        introspection_client_id: "introspector",
        introspection_client_secret: "secret"
      )

      assert {:error, message} = Provisioning.provision()
      assert message =~ "OAUTH_INTROSPECTION_CLIENT_ID must be a UUID"
      refute Repo.exists?(from c in Client, where: c.name == "MCP introspection client")
    end
  end

  test "HTTPS issuer inserts and verifies the introspection client" do
    client_id = Ecto.UUID.generate()
    secret = "introspect-secret-#{System.unique_integer([:positive])}"

    put_oauth_env(
      issuer: "https://app.example.com",
      introspection_client_id: client_id,
      introspection_client_secret: secret
    )

    assert :ok = Provisioning.provision()
    client = Repo.get!(Client, client_id)
    assert client.confidential
    assert client.secret == secret
    assert "introspect" in client.supported_grant_types
    assert "client_secret_basic" in client.token_endpoint_auth_methods
    assert client.metadata["role"] == "introspection"
    assert :ok = Provisioning.provision()
  end

  test "HTTPS issuer does not overwrite a mismatched introspection client" do
    client_id = Ecto.UUID.generate()

    {:ok, _} =
      %Client{}
      |> Client.create_changeset(%{
        id: client_id,
        name: "wrong",
        secret: "other-secret",
        confidential: true,
        pkce: false,
        public_refresh_token: false,
        public_revoke: false,
        redirect_uris: ["http://127.0.0.1/introspect"],
        authorize_scope: false,
        supported_grant_types: ["authorization_code"],
        token_endpoint_auth_methods: ["client_secret_basic"],
        metadata: %{"identity_basis" => "preregistered", "role" => "introspection"}
      })
      |> Repo.insert()

    put_oauth_env(
      issuer: "https://app.example.com",
      introspection_client_id: client_id,
      introspection_client_secret: "configured-secret"
    )

    assert {:error, message} = Provisioning.provision()
    assert message =~ "not overwriting"
    assert Repo.get!(Client, client_id).supported_grant_types == ["authorization_code"]
  end

  test "TokenResource.matches_value?/2 compares the stamped resource" do
    account = account_fixture()
    resource = Oauth.account_mcp_url(account.slug)
    client = Oauth.ensure_local_client!()
    value = "match-#{System.unique_integer([:positive])}"
    insert_token(client.id, value)

    refute TokenResource.matches_value?(value, resource)
    :ok = TokenResource.stamp_value(value, resource)
    assert TokenResource.matches_value?(value, resource)
    refute TokenResource.matches_value?(value, Oauth.account_mcp_url("other"))
    refute TokenResource.matches_value?(nil, resource)
  end

  test "resource-binding migration keeps existing token and consent ids" do
    user = user_fixture()
    account = account_fixture()
    client = Oauth.ensure_local_client!()
    resource = Oauth.account_mcp_url(account.slug)
    value = "survive-#{System.unique_integer([:positive])}"
    insert_token(client.id, value)
    consent = Consent.grant!(user, client.id, ["mcp:read"], resource, :dcr)

    replay_resource_binding_up()

    %{rows: token_rows} = Repo.query!("SELECT id FROM oauth_tokens WHERE value = $1", [value])
    {:ok, consent_bin} = Ecto.UUID.dump(consent.id)

    %{rows: consent_rows} =
      Repo.query!("SELECT id FROM oauth_consents WHERE id = $1", [consent_bin])

    assert token_rows != []
    assert consent_rows != []
    assert TokenResource.get_by_value(value)
    assert Consent.get(user.id, client.id, resource)
  end

  defp insert_token(client_id, value) do
    {:ok, id} = Ecto.UUID.dump(Ecto.UUID.generate())
    {:ok, client_bin} = Ecto.UUID.dump(client_id)

    Repo.query!(
      """
      INSERT INTO oauth_tokens (id, type, value, client_id, expires_at, inserted_at, updated_at)
      VALUES ($1, 'access_token', $2, $3, $4, NOW(), NOW())
      """,
      [id, value, client_bin, System.system_time(:second) + 60]
    )
  end

  defp replay_resource_binding_up do
    Repo.query!("ALTER TABLE oauth_tokens ADD COLUMN IF NOT EXISTS resource text")
    Repo.query!("ALTER TABLE oauth_consents ADD COLUMN IF NOT EXISTS resource text")

    Repo.query!(
      "CREATE INDEX IF NOT EXISTS oauth_tokens_resource_index ON oauth_tokens (resource)"
    )
  end

  defp resource_binding_migration_path do
    Path.expand(
      "../../../priv/repo/migrations/20261208100017_create_mcp_oauth_binding.exs",
      __DIR__
    )
  end
end
