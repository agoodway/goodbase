defmodule GoodBase.CredentialsTest do
  use GoodBase.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import GoodBase.{AccountsFixtures, AuthorizationFixtures}

  alias Boruta.Ecto.{AccessTokens, TokenStore}
  alias GoodBase.{Accounts, Credentials, Oauth, Repo, ServiceAccounts, TestEnv}
  alias GoodBase.Accounts.{Account, AdminApiKey, Scope, ServiceAccount, User}
  alias GoodBase.Oauth.{GrantLifecycle, ServiceTokens, TokenResource}
  alias GoodBase.ServiceAccounts.Credential

  @api [channel: :api]

  setup do
    %{account: account, user: user} = member_with_template_role("owner")
    service = service_account_fixture(account, permissions: ["files:view"])
    {credential, token} = service_account_credential_fixture(service)

    %{account: account, user: user, service: service, credential: credential, token: token}
  end

  defp configure(key, entries) do
    current = Application.get_env(:goodbase, key, [])
    TestEnv.put_env_on_exit(:goodbase, key, Keyword.merge(current, entries))
  end

  defp human(opts \\ []),
    do: Keyword.merge([channel: :api, resource: Oauth.api_url()], opts)

  defp update!(schema, id, set),
    do: {1, _} = Repo.update_all(from(r in schema, where: r.id == ^id), set: set)

  describe "a service account key" do
    test "becomes a loaded account scope", ctx do
      assert {:ok, auth} = Credentials.authenticate_bearer(ctx.token, @api)
      assert auth.kind == :service_api_key
      assert Scope.external_service?(auth.scope)
      assert auth.scope.account.id == ctx.account.id
      assert auth.scope.service_account.id == ctx.service.id
      assert auth.scope.permissions == MapSet.new(["files:view"])
      assert auth.scopes == ["api:read", "api:write", "mcp:read", "mcp:write"]
      assert auth.oauth_info == nil
      assert auth.admin_api_key == nil
      assert %{id: id, kind: :api_key, name: "Test key", oauth_client_id: nil} = auth.credential
      assert id == ctx.credential.id
      refute inspect(auth) =~ ctx.token
      refute inspect(auth) =~ ctx.credential.secret_hash
    end

    test "is refused once revoked, expired or paused", ctx do
      past = DateTime.add(DateTime.utc_now(), -1)

      for {schema, id, set, reset, error} <- [
            {Credential, ctx.credential.id, [expires_at: past],
             [expires_at: DateTime.add(DateTime.utc_now(), 60)], :token_expired},
            {Accounts.ServiceAccount, ctx.service.id, [status: :suspended], [status: :active],
             :account_inactive},
            {Account, ctx.account.id, [status: :suspended], [status: :active], :account_inactive},
            {Accounts.ServiceAccount, ctx.service.id, [status: :revoked], [status: :active],
             :token_revoked},
            {Credential, ctx.credential.id, [status: :revoked, revoked_at: past], nil,
             :token_revoked}
          ] do
        update!(schema, id, set)
        assert Credentials.authenticate_bearer(ctx.token, @api) == {:error, error}

        if reset do
          update!(schema, id, reset)
          assert {:ok, _} = Credentials.authenticate_bearer(ctx.token, @api)
        end
      end
    end

    test "works only in its own account", ctx do
      assert {:ok, _} =
               Credentials.authenticate_bearer(ctx.token, @api ++ [account: ctx.account])

      assert {:error, :account_mismatch} =
               Credentials.authenticate_bearer(ctx.token, @api ++ [account: account_fixture()])
    end

    test "can be turned away as a kind, before looking it up", ctx do
      opts = @api ++ [allow_service_account: false]
      unknown = "sk_sa_" <> String.duplicate("a", 43)

      assert {:error, :forbidden_credential_kind} =
               Credentials.authenticate_bearer(ctx.token, opts)

      assert {:error, :forbidden_credential_kind} =
               Credentials.authenticate_bearer(unknown, opts)
    end
  end

  describe "an admin key" do
    test "needs allow_admin_key" do
      {key, token} = admin_api_key_fixture(scopes: ["api:read"], cross_account: true)

      assert {:error, :forbidden_credential_kind} = Credentials.authenticate_bearer(token, @api)

      assert {:ok, auth} =
               Credentials.authenticate_bearer(token, @api ++ [allow_admin_key: true])

      assert auth.kind == :admin_api_key
      assert auth.admin_api_key.id == key.id
      assert auth.scopes == ["api:read"]
      assert auth.scope.user.id == key.admin_user_id
      assert auth.scope.admin_api_key == %{id: key.id, cross_account: true}
      assert auth.scope.account == nil
      refute inspect(auth) =~ token
      refute inspect(auth) =~ key.token_hash
    end

    test "is refused once revoked, expired or its owner changed" do
      {key, token} = admin_api_key_fixture()
      past = DateTime.add(DateTime.utc_now(), -1)
      opts = @api ++ [allow_admin_key: true]

      update!(User, key.admin_user_id, confirmed_at: nil)
      assert {:error, :user_unconfirmed} = Credentials.authenticate_bearer(token, opts)
      update!(User, key.admin_user_id, superadmin: false)
      assert {:error, :invalid_token} = Credentials.authenticate_bearer(token, opts)
      update!(AdminApiKey, key.id, expires_at: past)
      assert {:error, :token_expired} = Credentials.authenticate_bearer(token, opts)
      update!(AdminApiKey, key.id, status: :revoked, revoked_at: past)
      assert {:error, :token_revoked} = Credentials.authenticate_bearer(token, opts)
    end
  end

  describe "a person's OAuth token" do
    test "on the API becomes the user, with the live grant", ctx do
      %{token: token, client: client, grant: grant} =
        oauth_access_fixture(ctx.user, scopes: ["api:read"])

      assert {:ok, auth} = Credentials.authenticate_bearer(token, human())
      assert auth.kind == :human_oauth
      assert auth.scope.user.id == ctx.user.id
      assert auth.scope.account == nil
      assert auth.scopes == ["api:read"]
      assert auth.credential.id == grant.id
      assert auth.credential.oauth_client_id == client.id
      assert auth.oauth_info.api_grant_id == grant.id
      refute inspect(auth, limit: :infinity) =~ token
      assert auth.oauth_info.api_grant_generation == grant.generation
      assert auth.oauth_info.sub == ctx.user.id
      assert auth.oauth_info.client_id == client.id
      assert auth.oauth_info.resource == Oauth.api_url()
      assert %DateTime{} = auth.oauth_info.expires_at
      assert auth.admin_api_key == nil
    end

    test "on an MCP endpoint becomes the user", ctx do
      url = Oauth.account_mcp_url(ctx.account.slug)
      token = oauth_access_token_fixture(ctx.user, resource: url, scopes: ["mcp:read"])

      assert {:ok, auth} =
               Credentials.authenticate_bearer(token, channel: :mcp, resource: url)

      assert auth.kind == :human_oauth
      assert auth.scope.user.id == ctx.user.id
      assert auth.scopes == ["mcp:read"]
      assert auth.credential.id == nil
    end

    test "works only on the resource and channel it was issued for", ctx do
      url = Oauth.account_mcp_url(ctx.account.slug)
      api = oauth_access_token_fixture(ctx.user)
      mcp = oauth_access_token_fixture(ctx.user, resource: url)

      for {token, opts} <- [
            {api, [channel: :api]},
            {api, [channel: :api, resource: nil]},
            {api, [channel: :mcp, resource: url]},
            {api, [channel: :mcp, resource: Oauth.api_url()]},
            {mcp, [channel: :mcp, resource: Oauth.admin_mcp_url()]},
            {mcp, human()}
          ] do
        assert Credentials.authenticate_bearer(token, opts) == {:error, :invalid_token}
      end
    end

    test "can be turned away as a kind", ctx do
      token = oauth_access_token_fixture(ctx.user)

      assert {:error, :forbidden_credential_kind} =
               Credentials.authenticate_bearer(token, human(allow_human_oauth: false))
    end

    test "is refused once expired", ctx do
      token = oauth_access_token_fixture(ctx.user, expires_in: -5)
      assert {:error, :token_expired} = Credentials.authenticate_bearer(token, human())
    end

    test "revoked in the database is refused although the cache still holds it", ctx do
      url = Oauth.account_mcp_url(ctx.account.slug)

      for {resource, channel} <- [{Oauth.api_url(), :api}, {url, :mcp}] do
        %{token: token, row: row} = oauth_access_fixture(ctx.user, resource: resource)
        opts = [channel: channel, resource: resource]
        assert %{} = AccessTokens.get_by(value: token)
        assert {:ok, _} = Credentials.authenticate_bearer(token, opts)

        update!(TokenResource, row.id, revoked_at: DateTime.utc_now())
        assert {:ok, %{revoked_at: nil}} = TokenStore.get([value: token], ["access_token"])
        assert {:error, :token_revoked} = Credentials.authenticate_bearer(token, opts)
      end
    end

    test "dies with its API grant", ctx do
      revoked = oauth_access_fixture(ctx.user)
      update!(GrantLifecycle, revoked.grant.id, revoked_at: DateTime.utc_now())
      assert {:error, :invalid_token} = Credentials.authenticate_bearer(revoked.token, human())

      regranted = oauth_access_fixture(ctx.user)
      update!(GrantLifecycle, regranted.grant.id, generation: regranted.grant.generation + 1)
      assert {:error, :invalid_token} = Credentials.authenticate_bearer(regranted.token, human())
    end

    test "needs a confirmed, existing user", ctx do
      url = Oauth.account_mcp_url(ctx.account.slug)
      api = oauth_access_token_fixture(ctx.user)
      %{token: mcp, row: row} = oauth_access_fixture(ctx.user, resource: url)
      opts = [channel: :mcp, resource: url]

      update!(User, ctx.user.id, confirmed_at: nil)
      assert {:error, :user_unconfirmed} = Credentials.authenticate_bearer(api, human())
      assert {:error, :user_unconfirmed} = Credentials.authenticate_bearer(mcp, opts)

      for sub <- [Ecto.UUID.generate(), "not-a-user", nil] do
        update!(TokenResource, row.id, sub: sub)
        assert {:error, :invalid_token} = Credentials.authenticate_bearer(mcp, opts)
      end
    end
  end

  test "a service account's OAuth client never authenticates as a person", ctx do
    client = oauth_client_fixture(metadata: %{"identity_basis" => "service_account"})
    token = oauth_access_token_fixture(ctx.user, client: client)

    assert {:error, :invalid_token} = Credentials.authenticate_bearer(token, human())

    assert {:error, :invalid_token} =
             Credentials.authenticate_bearer(token, human(allow_human_oauth: false))
  end

  describe "a service account's OAuth token" do
    setup ctx do
      {credential, _secret} = service_account_oauth_client_fixture(ctx.service)
      scope = "api:read api:write"
      {:ok, %{access_token: token}} = ServiceTokens.issue(credential, Oauth.api_url(), scope)
      %{client: credential, oauth: token}
    end

    test "loads the service account's scope with the token's own scopes", ctx do
      id = ctx.client.oauth_client_id
      url = Oauth.api_url()
      {:ok, %{access_token: narrow}} = ServiceTokens.issue(ctx.client, url, "api:read")
      row = TokenResource.get_by_value(narrow)

      assert {:ok, auth} = Credentials.authenticate_bearer(narrow, human(account: ctx.account))
      assert auth.kind == :service_oauth
      assert auth.scopes == ["api:read"]
      assert Scope.external_service?(auth.scope)
      assert auth.scope.service_account.id == ctx.service.id
      assert auth.scope.service_credential.kind == :oauth_client
      # Access rules read the scopes here, so the client's wider ones must not show.
      assert auth.scope.service_credential.scopes == ["api:read"]
      assert auth.scope.permissions == MapSet.new(["files:view"])
      assert auth.credential.id == ctx.client.id
      assert auth.credential.kind == :oauth_client
      assert auth.credential.oauth_client_id == id
      assert DateTime.to_unix(auth.credential.expires_at) == row.expires_at
      assert %{client_id: ^id, sub: nil, proof: nil, resource: ^url} = auth.oauth_info
      assert auth.admin_api_key == nil
    end

    test "follows the client's scopes down but never up", ctx do
      scopes = fn ->
        with {:ok, auth} <- Credentials.authenticate_bearer(ctx.oauth, human()), do: auth.scopes
      end

      assert scopes.() == ["api:read", "api:write"]
      update!(Credential, ctx.client.id, scopes: ["api:read", "mcp:read"])
      assert scopes.() == ["api:read"]
      update!(Credential, ctx.client.id, scopes: ["mcp:read"])
      assert scopes.() == {:error, :invalid_token}

      {:ok, %{access_token: narrow}} =
        ServiceTokens.issue(
          ctx.client,
          Oauth.account_mcp_url(ctx.account.slug),
          "mcp:read"
        )

      update!(Credential, ctx.client.id, scopes: ["mcp:read", "mcp:write"])
      opts = [channel: :mcp, resource: Oauth.account_mcp_url(ctx.account.slug)]
      assert {:ok, %{scopes: ["mcp:read"]}} = Credentials.authenticate_bearer(narrow, opts)
    end

    test "names why it was refused", ctx do
      past = DateTime.add(DateTime.utc_now(), -1)

      for {schema, id, stop, restore, error} <- [
            {Credential, ctx.client.id, [expires_at: past], [expires_at: nil], :token_expired},
            {Credential, ctx.client.id, [status: :revoked, revoked_at: past],
             [status: :active, revoked_at: nil], :token_revoked},
            {ServiceAccount, ctx.service.id, [status: :suspended], [status: :active],
             :account_inactive},
            {Account, ctx.account.id, [status: :suspended], [status: :active], :account_inactive}
          ] do
        update!(schema, id, stop)
        assert {:error, ^error} = Credentials.authenticate_bearer(ctx.oauth, human())
        update!(schema, id, restore)
        assert {:ok, _} = Credentials.authenticate_bearer(ctx.oauth, human())
      end

      row = TokenResource.get_by_value(ctx.oauth)
      update!(TokenResource, row.id, expires_at: System.system_time(:second) - 1)
      assert {:error, :token_expired} = Credentials.authenticate_bearer(ctx.oauth, human())
      update!(TokenResource, row.id, revoked_at: past)
      assert {:error, :token_revoked} = Credentials.authenticate_bearer(ctx.oauth, human())
    end

    test "works only for its resource, its account and callers that take service accounts", ctx do
      for {opts, error} <- [
            {human(allow_service_account: false), :forbidden_credential_kind},
            {human(account: account_fixture()), :account_mismatch},
            {[channel: :api], :invalid_token},
            {human(channel: :mcp), :invalid_token},
            {[channel: :mcp, resource: Oauth.account_mcp_url(ctx.account.slug)], :invalid_token}
          ] do
        assert {:error, ^error} = Credentials.authenticate_bearer(ctx.oauth, opts)
      end

      assert {:ok, _} =
               Credentials.authenticate_bearer(ctx.oauth, human(allow_human_oauth: false))
    end

    test "is refused without a credential, or if it names a person", ctx do
      row = TokenResource.get_by_value(ctx.oauth)
      update!(TokenResource, row.id, sub: ctx.user.id)
      assert {:error, :invalid_token} = Credentials.authenticate_bearer(ctx.oauth, human())
      update!(TokenResource, row.id, sub: nil)
      Repo.delete!(ctx.client)
      assert {:error, :invalid_token} = Credentials.authenticate_bearer(ctx.oauth, human())
    end

    test "records the use of its client", ctx do
      update!(Credential, ctx.client.id, last_used_at: nil)
      {:ok, auth} = Credentials.authenticate_bearer(ctx.oauth, human(touch: false))
      assert Repo.reload!(ctx.client).last_used_at == nil
      assert :ok = Credentials.touch(auth)
      assert Repo.reload!(ctx.client).last_used_at
    end
  end

  test "unknown and malformed tokens are invalid", ctx do
    legacy = "gb_" <> String.duplicate("a", 43)

    for token <- [
          "",
          "nope",
          legacy,
          ctx.token <> "a",
          String.slice(ctx.token, 0..-2//1),
          "sk_sa_" <> String.duplicate("a", 43),
          "sk_adm_" <> String.duplicate("a", 43),
          "nul\0",
          <<255, 254>>
        ] do
      assert Credentials.authenticate_bearer(token, human(allow_admin_key: true)) ==
               {:error, :invalid_token}
    end
  end

  test "the channel is required" do
    assert_raise KeyError, fn -> Credentials.authenticate_bearer("x", []) end
    assert_raise ArgumentError, fn -> Credentials.authenticate_bearer("x", channel: :web) end
  end

  test "a failing database is unavailable, not an invalid token", ctx do
    human = oauth_access_token_fixture(ctx.user)
    service = service_account_access_token_fixture(ctx.service)
    {_, admin} = admin_api_key_fixture()

    Repo.transaction(fn ->
      # PostgreSQL refuses every query after an error inside a transaction.
      assert {:error, _} = Repo.query("SELECT * FROM no_such_table")

      log =
        capture_log(fn ->
          for token <- [ctx.token, human, service, admin] do
            assert {:error, :unavailable} =
                     Credentials.authenticate_bearer(token, human(allow_admin_key: true))
          end
        end)

      for token <- [ctx.token, human, service, admin], do: refute(log =~ token)
      Repo.rollback(:done)
    end)

    assert {:ok, _} = Credentials.authenticate_bearer(ctx.token, @api)
  end

  describe "touch/1" do
    test "records use, unless the caller asks to wait", ctx do
      {:ok, auth} = Credentials.authenticate_bearer(ctx.token, @api ++ [touch: false])
      assert Repo.reload!(ctx.credential).last_used_at == nil
      assert :ok = Credentials.touch(auth)
      assert %DateTime{} = Repo.reload!(ctx.credential).last_used_at

      {key, token} = admin_api_key_fixture()
      opts = @api ++ [allow_admin_key: true, touch: false]
      {:ok, auth} = Credentials.authenticate_bearer(token, opts)
      assert Repo.reload!(key).last_used_at == nil
      assert :ok = Credentials.touch(auth)
      assert %DateTime{} = Repo.reload!(key).last_used_at
    end

    test "happens on success by default, and not on a refusal", ctx do
      other = account_fixture()
      Credentials.authenticate_bearer(ctx.token, @api ++ [account: other])
      assert Repo.reload!(ctx.credential).last_used_at == nil
      {:ok, _} = Credentials.authenticate_bearer(ctx.token, @api)
      assert Repo.reload!(ctx.credential).last_used_at
    end

    test "writes at most once a minute", ctx do
      recent = DateTime.add(DateTime.utc_now(), -30)
      update!(Credential, ctx.credential.id, last_used_at: recent)
      {:ok, _} = Credentials.authenticate_bearer(ctx.token, @api)
      assert Repo.reload!(ctx.credential).last_used_at == recent

      update!(Credential, ctx.credential.id, last_used_at: DateTime.add(recent, -60))
      {:ok, _} = Credentials.authenticate_bearer(ctx.token, @api)
      assert DateTime.after?(Repo.reload!(ctx.credential).last_used_at, recent)
    end

    test "does nothing for a person", ctx do
      token = oauth_access_token_fixture(ctx.user)
      {:ok, auth} = Credentials.authenticate_bearer(token, human(touch: false))
      assert :ok = Credentials.touch(auth)
    end
  end

  describe "validate!/0" do
    test "accepts the defaults and custom prefixes" do
      assert :ok = Credentials.validate!()
      assert Credentials.prefixes() == ["sk_sa_", "gbsa_sec_", "sk_adm_"]
      configure(Credential, api_key_prefix: "acme_sa_")
      assert :ok = Credentials.validate!()
    end

    test "a custom prefix is the one that authenticates", ctx do
      configure(Credential, api_key_prefix: "acme_sa_")
      assert "acme_sa_" <> _ = token = service_account_api_key_fixture(ctx.service)
      assert {:ok, _} = Credentials.authenticate_bearer(token, @api)
      assert {:error, :invalid_token} = Credentials.authenticate_bearer(ctx.token, @api)
    end

    test "rejects malformed and overlapping prefixes" do
      for {module, key, value} <- [
            {Credential, :api_key_prefix, ""},
            {Credential, :api_key_prefix, nil},
            {Credential, :api_key_prefix, "acme"},
            {Credential, :api_key_prefix, "ac me_"},
            {Credential, :api_key_prefix, "sk_adm_"},
            {Credential, :oauth_secret_prefix, "sk_"},
            {AdminApiKey, :token_prefix, "sk_sa_x_"}
          ] do
        configure(module, [{key, value}])
        assert_raise ArgumentError, fn -> Credentials.validate!() end
        Application.put_env(:goodbase, module, [])
      end
    end

    test "rejects permissions that may not be offered" do
      for name <- ["nope:nope", "service_accounts:manage", "roles:manage", "crm:import"] do
        configure(ServiceAccounts, external_permissions: [name])
        assert_raise ArgumentError, ~r/external_permissions/, fn -> Credentials.validate!() end
        refute MapSet.member?(ServiceAccounts.external_permissions(), name)
      end
    end
  end

  test "scrub/2 removes issued secrets from text and leaves the rest", ctx do
    {_, admin} = admin_api_key_fixture()
    secret = Credentials.Token.generate("gbsa_sec_")

    text = "a #{ctx.token} b #{admin}, c #{secret}"
    assert Credentials.scrub(text, "[X]") == "a [X] b [X], c [X]"
    assert Credentials.scrub("sk_sa_ is a prefix", "[X]") == "sk_sa_ is a prefix"

    shown = ctx.credential.secret_prefix
    assert Credentials.scrub(shown, "[X]") == shown
  end
end
