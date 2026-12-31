defmodule GoodBase.ServiceAccounts.CredentialsTest do
  use GoodBase.DataCase, async: false

  import Ecto.Query
  import GoodBase.{AccountsFixtures, AuthorizationFixtures}

  alias Boruta.Ecto.{AccessTokens, TokenStore}
  alias Boruta.Ecto.Client
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Accounts, Audit, Authorization, Oauth, Repo, ServiceAccounts, TestEnv}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Accounts.ServiceAccount.{Event, Permission}
  alias GoodBase.Authorization.Catalog
  alias GoodBase.Oauth.{ServiceTokens, TokenResource}
  alias GoodBase.ServiceAccounts.{Credential, Credentials}

  defmodule Loader do
    def load_scope(scope, :service_account),
      do: %{scope | user: :forged, owner?: true, assigns: %{loaded: true}}
  end

  setup do
    %{account: account, user: user} = member_with_template_role("owner")
    owner = account_scope_fixture(user, account)

    service =
      service_account_fixture(account, permissions: ["files:view", "files:upload"])

    %{account: account, user: user, owner: owner, service: service}
  end

  defp configure(key, entries) do
    current = Application.get_env(:goodbase, key, [])
    TestEnv.put_env_on_exit(:goodbase, key, Keyword.merge(current, entries))
  end

  defp attrs(overrides \\ %{}) do
    Map.merge(
      %{
        name: "CI",
        scopes: ["api:read"],
        expires_at: DateTime.add(DateTime.utc_now(), 30, :day)
      },
      overrides
    )
  end

  defp enable_audit,
    do:
      TestEnv.put_env_on_exit(:goodbase, Audit,
        api_key: "test",
        base_url: "https://goodaudit.test"
      )

  defp audited(action) do
    Repo.all(
      from r in "runs", prefix: "pgflow", where: r.flow_slug == "audit_deliver", select: r.input
    )
    |> Enum.map(& &1["entry"])
    |> Enum.filter(&(&1["action"] == action))
  end

  defp live_scope(service, opts \\ []) do
    token = service_account_api_key_fixture(service, opts)
    {:ok, credential, service, account} = Credentials.verify_api_key(token)
    {:ok, scope} = Credentials.load_scope(service, account, credential)
    scope
  end

  defp oauth_credential(service, user) do
    client = oauth_client_fixture(metadata: %{"identity_basis" => "service_account"})
    %{token: token} = oauth_access_fixture(user, client: client)

    credential =
      Repo.insert!(%Credential{
        account_id: service.account_id,
        service_account_id: service.id,
        kind: :oauth_client,
        oauth_client_id: client.id,
        name: "Client",
        scopes: ["api:read"],
        secret_prefix: "gbsa_sec_x",
        secret_hash: Ecto.UUID.generate(),
        created_by_user_id: user.id
      })

    assert %{} = AccessTokens.get_by(value: token)
    assert {:ok, _} = TokenStore.get([value: token], ["access_token"])
    %{client: client, token: token, credential: credential}
  end

  describe "create_api_key/3" do
    test "returns the token once and stores only its hash", ctx do
      assert {:ok, %Credential{} = credential, token} =
               Credentials.create_api_key(ctx.owner, ctx.service.id, attrs())

      assert "sk_sa_" <> random = token
      assert byte_size(random) == 43
      assert Credentials.api_key_format?(token)
      assert credential.kind == :api_key
      assert credential.status == :active
      assert credential.created_by_user_id == ctx.user.id
      assert String.starts_with?(token, credential.secret_prefix)
      assert byte_size(credential.secret_prefix) < 20

      stored = Repo.reload!(credential)
      refute stored.secret_hash == token
      refute inspect(stored) =~ stored.secret_hash
      refute inspect(Map.from_struct(stored)) =~ token
    end

    test "records who created it, without the secret", ctx do
      enable_audit()
      {:ok, credential, token} = Credentials.create_api_key(ctx.owner, ctx.service.id, attrs())

      assert [event] =
               Repo.all(from e in Event, where: e.service_account_id == ^ctx.service.id)

      assert event.action == "credential_created"
      assert event.actor_id == ctx.user.id
      assert event.details["credential_id"] == credential.id

      assert [entry] = audited("service_account_credential.created")
      assert entry["actor_id"] == ctx.user.id
      assert entry["external_tenant_id"] == ctx.account.id
      assert entry["resource_id"] == credential.id
      assert entry["metadata"]["service_account_id"] == ctx.service.id

      for recorded <- [inspect(event), inspect(entry)] do
        refute recorded =~ token
        refute recorded =~ credential.secret_hash
      end
    end

    test "requires a name, known scopes and a future expiry", ctx do
      for {field, value} <- [
            name: "",
            name: String.duplicate("a", 101),
            # One grapheme of seven code points each.
            name: String.duplicate("\u{1F468}\u200D\u{1F469}\u200D\u{1F467}\u200D\u{1F466}", 60),
            name: "a\0b",
            name: "a\xFF",
            scopes: [],
            scopes: ["api:read", "nope:read"],
            expires_at: nil,
            expires_at: DateTime.add(DateTime.utc_now(), -1)
          ] do
        assert {:error, %Ecto.Changeset{} = changeset} =
                 Credentials.create_api_key(ctx.owner, ctx.service.id, attrs(%{field => value}))

        assert Keyword.has_key?(changeset.errors, field)
      end

      assert {:ok, []} = Credentials.list_credentials(ctx.owner, ctx.service.id)
    end

    test "ignores fields the caller may not set", ctx do
      forged = attrs(%{kind: :oauth_client, status: :revoked, secret_hash: "x", account_id: "y"})
      assert {:ok, credential, _} = Credentials.create_api_key(ctx.owner, ctx.service.id, forged)
      assert credential.kind == :api_key
      assert credential.status == :active
      assert credential.account_id == ctx.account.id
    end

    test "leaves a key that the database never lets go without a scope", ctx do
      assert {:ok, credential, _} = Credentials.create_api_key(ctx.owner, ctx.service.id, attrs())

      assert_raise Ecto.ConstraintError, ~r/service_account_credentials_scopes_non_empty/, fn ->
        Repo.update!(Ecto.Changeset.change(credential, scopes: []))
      end
    end

    test "is capped per service account, not counting revoked or expired ones", ctx do
      configure(ServiceAccounts, max_credentials_per_service: 2)
      past = DateTime.add(DateTime.utc_now(), -1)
      service_account_credential_fixture(ctx.service, expires_at: past)

      {:ok, first, _} = Credentials.create_api_key(ctx.owner, ctx.service.id, attrs())
      {:ok, _, _} = Credentials.create_api_key(ctx.owner, ctx.service.id, attrs())

      assert {:error, :credential_limit} =
               Credentials.create_api_key(ctx.owner, ctx.service.id, attrs())

      other = service_account_fixture(ctx.account)
      assert {:ok, _, _} = Credentials.create_api_key(ctx.owner, other.id, attrs())

      {:ok, _} = Credentials.revoke_credential(ctx.owner, ctx.service.id, first.id)
      assert {:ok, _, _} = Credentials.create_api_key(ctx.owner, ctx.service.id, attrs())
    end

    test "needs an active service account of the same account", ctx do
      for status <- [:suspended, :revoked] do
        service = service_account_fixture(ctx.account, status: status)

        assert {:error, :service_account_inactive} =
                 Credentials.create_api_key(ctx.owner, service.id, attrs())
      end

      foreign = service_account_fixture(account_fixture())

      for id <- [foreign.id, Ecto.UUID.generate(), "nope"] do
        assert {:error, :not_found} = Credentials.create_api_key(ctx.owner, id, attrs())
      end
    end

    test "a manager cannot mint a key that can do more than they can", ctx do
      configure(ServiceAccounts,
        external_permissions: ["files:view", "files:manage"]
      )

      user = user_fixture()
      membership = account_user_fixture(user, ctx.account, :member)

      role =
        role_fixture(ctx.account,
          permissions: ["service_accounts:view", "service_accounts:manage"]
        )

      assign_role(membership, role)
      manager = account_scope_fixture(user, ctx.account)
      refute MapSet.member?(manager.permissions, "files:manage")

      strong = service_account_fixture(ctx.account, permissions: ["files:manage"])
      assert {:error, :unauthorized} = Credentials.create_api_key(manager, strong.id, attrs())
      assert {:ok, _, _} = Credentials.create_api_key(ctx.owner, strong.id, attrs())

      weak = service_account_fixture(ctx.account)
      assert {:ok, _, _} = Credentials.create_api_key(manager, weak.id, attrs())

      for service <- [weak, strong] do
        Repo.insert!(%Permission{
          account_id: ctx.account.id,
          service_account_id: service.id,
          name: "retired:use"
        })
      end

      assert {:ok, _, _} = Credentials.create_api_key(manager, weak.id, attrs())
      assert {:error, :unauthorized} = Credentials.create_api_key(manager, strong.id, attrs())
    end
  end

  describe "create_oauth_client/3" do
    test "returns the secret once and gives the OAuth library another", ctx do
      enable_audit()

      assert {:ok, %Credential{kind: :oauth_client} = credential, secret} =
               Credentials.create_oauth_client(ctx.owner, ctx.service.id, attrs())

      assert "gbsa_sec_" <> random = secret
      assert byte_size(random) == 43
      assert String.starts_with?(secret, credential.secret_prefix)
      assert byte_size(credential.secret_prefix) < 20

      client = Repo.get!(Client, credential.oauth_client_id)
      assert Oauth.identity_basis(client) == :service_account
      assert client.confidential
      refute client.pkce or client.public_revoke or client.public_refresh_token
      assert client.supported_grant_types == ["client_credentials", "revoke"]
      assert client.redirect_uris == []
      assert client.access_token_ttl == 900
      assert client.metadata["service_account_id"] == ctx.service.id
      assert client.metadata["account_id"] == ctx.account.id
      refute client.secret == secret

      assert [event] = Repo.all(from e in Event, where: e.service_account_id == ^ctx.service.id)
      assert event.action == "credential_created"
      assert event.details["kind"] == "oauth_client"
      assert event.details["oauth_client_id"] == client.id
      assert [entry] = audited("service_account_credential.created")
      assert entry["resource_id"] == credential.id

      for recorded <- [event, entry, credential, Repo.reload!(credential), client],
          hidden <- [secret, credential.secret_hash] do
        refute inspect(recorded) =~ hidden
      end
    end

    test "has an optional expiry and otherwise the rules of an API key", ctx do
      clients = Repo.aggregate(Client, :count)

      for {field, value} <- [
            name: "",
            name: "a\0b",
            scopes: [],
            scopes: ["api:read", "nope:read"],
            expires_at: DateTime.add(DateTime.utc_now(), -1)
          ] do
        assert {:error, %Ecto.Changeset{} = changeset} =
                 Credentials.create_oauth_client(
                   ctx.owner,
                   ctx.service.id,
                   attrs(%{field => value})
                 )

        assert Keyword.has_key?(changeset.errors, field)
      end

      suspended = service_account_fixture(ctx.account, status: :suspended)

      assert {:error, :service_account_inactive} =
               Credentials.create_oauth_client(ctx.owner, suspended.id, attrs())

      foreign = service_account_fixture(account_fixture())

      assert {:error, :not_found} =
               Credentials.create_oauth_client(ctx.owner, foreign.id, attrs())

      assert {:error, :nested_transaction} =
               Repo.transact(fn ->
                 Credentials.create_oauth_client(ctx.owner, ctx.service.id, attrs())
               end)

      assert Repo.aggregate(Client, :count) == clients

      assert {:ok, %{expires_at: nil}, _} =
               Credentials.create_oauth_client(
                 ctx.owner,
                 ctx.service.id,
                 attrs(%{expires_at: nil})
               )
    end

    test "counts towards the same limit as API keys", ctx do
      configure(ServiceAccounts, max_credentials_per_service: 2)
      {:ok, _, _} = Credentials.create_api_key(ctx.owner, ctx.service.id, attrs())
      {:ok, _, _} = Credentials.create_oauth_client(ctx.owner, ctx.service.id, attrs())

      for create <- [&Credentials.create_api_key/3, &Credentials.create_oauth_client/3] do
        assert {:error, :credential_limit} = create.(ctx.owner, ctx.service.id, attrs())
      end
    end

    test "is refused to a caller who lacks a permission of the service account", ctx do
      configure(ServiceAccounts, external_permissions: ["files:view", "files:manage"])
      user = user_fixture()
      membership = account_user_fixture(user, ctx.account, :member)

      role =
        role_fixture(ctx.account,
          permissions: ["service_accounts:view", "service_accounts:manage"]
        )

      assign_role(membership, role)
      manager = account_scope_fixture(user, ctx.account)
      strong = service_account_fixture(ctx.account, permissions: ["files:manage"])
      weak = service_account_fixture(ctx.account)

      assert {:error, :unauthorized} =
               Credentials.create_oauth_client(manager, strong.id, attrs())

      assert {:ok, _, _} = Credentials.create_oauth_client(manager, weak.id, attrs())

      viewer = user_fixture()
      account_user_fixture(viewer, ctx.account, :member)
      viewer = account_scope_fixture(viewer, ctx.account)
      assert {:error, :unauthorized} = Credentials.create_oauth_client(viewer, weak.id, attrs())
      scope = live_scope(ctx.service)
      assert {:error, :unauthorized} = Credentials.create_oauth_client(scope, weak.id, attrs())
    end

    test "does not create a missing OAuth scope", ctx do
      Repo.delete_all(from s in "oauth_scopes", where: s.name == "mcp:read")

      assert {:ok, credential, _} =
               Credentials.create_oauth_client(
                 ctx.owner,
                 ctx.service.id,
                 attrs(%{scopes: ["mcp:read"]})
               )

      assert credential.scopes == ["mcp:read"]
      refute Repo.exists?(from s in "oauth_scopes", where: s.name == "mcp:read")
    end

    test "revoking it stops its secret, its client and its tokens", ctx do
      {:ok, credential, secret} =
        Credentials.create_oauth_client(ctx.owner, ctx.service.id, attrs())

      id = credential.oauth_client_id
      {:ok, %{access_token: token}} = ServiceTokens.issue(credential, Oauth.api_url(), "api:read")
      assert {:ok, _, _, _} = Credentials.verify_oauth_client_secret(id, secret)
      assert {:ok, _} = Credentials.revoke_credential(ctx.owner, ctx.service.id, credential.id)

      assert {:error, :token_revoked} = Credentials.verify_oauth_client_secret(id, secret)
      assert {:error, :token_revoked} = Credentials.verify_oauth_client(id)
      assert Repo.get!(Client, id).supported_grant_types == []
      assert TokenResource.get_by_value(token).revoked_at
    end
  end

  test "a superadmin scope mixed with a credential cannot suspend or delete", ctx do
    {credential, _} = service_account_credential_fixture(ctx.service)

    mixed = %{
      Scope.for_user(superadmin_fixture())
      | service_credential: %{
          kind: :api_key,
          id: credential.id,
          oauth_client_id: nil,
          scopes: ["api:read"]
        }
    }

    assert {:error, :unauthorized} = Accounts.delete_account(mixed, ctx.account)

    assert {:error, :unauthorized} =
             Accounts.update_account_status(mixed, ctx.account.id, :suspended)

    assert {:error, :unauthorized} = Accounts.delete_user(mixed, user_fixture())
    assert {:error, :unauthorized} = Accounts.delete_user(mixed, mixed.user)
    assert Repo.reload(ctx.account)
    assert Repo.reload(mixed.user)
  end

  test "only live human members with the permission manage credentials", ctx do
    {credential, _} = service_account_credential_fixture(ctx.service)
    member = user_fixture()
    account_user_fixture(member, ctx.account, :member)

    for scope <- [
          account_scope_fixture(member, ctx.account),
          live_scope(ctx.service),
          %{ctx.owner | impersonator: %{}},
          %{ctx.owner | admin_api_key: %{id: "k", cross_account: true}},
          %{ctx.owner | service_credential: %{kind: :api_key, id: credential.id}}
        ] do
      assert {:error, :unauthorized} = Credentials.list_credentials(scope, ctx.service.id)
      assert {:error, :unauthorized} = Credentials.create_api_key(scope, ctx.service.id, attrs())

      assert {:error, :unauthorized} =
               Credentials.revoke_credential(scope, ctx.service.id, credential.id)
    end

    assert Repo.reload!(credential).status == :active
  end

  test "list_credentials/3 filters by status and kind, and only within the service", ctx do
    {active, _} = service_account_credential_fixture(ctx.service)
    {revoked, _} = service_account_credential_fixture(ctx.service)
    {:ok, _} = Credentials.revoke_credential(ctx.owner, ctx.service.id, revoked.id)
    service_account_credential_fixture(ctx.account)

    ids = fn opts ->
      {:ok, rows} = Credentials.list_credentials(ctx.owner, ctx.service.id, opts)
      Enum.sort(Enum.map(rows, & &1.id))
    end

    assert ids.([]) == Enum.sort([active.id, revoked.id])
    assert ids.(status: :active) == [active.id]
    assert ids.(status: :revoked) == [revoked.id]
    assert ids.(kind: :oauth_client) == []

    for opts <- [[status: :gone], [name: "x"], %{}] do
      assert {:error, :invalid_options} =
               Credentials.list_credentials(ctx.owner, ctx.service.id, opts)
    end

    foreign = service_account_fixture(account_fixture())
    assert {:error, :not_found} = Credentials.list_credentials(ctx.owner, foreign.id)
  end

  describe "revoke_credential/3" do
    test "stops the key for good and can be repeated", ctx do
      enable_audit()
      {credential, token} = service_account_credential_fixture(ctx.service)

      assert {:ok, revoked} =
               Credentials.revoke_credential(ctx.owner, ctx.service.id, credential.id)

      assert revoked.status == :revoked
      assert revoked.revoked_by_user_id == ctx.user.id
      assert %DateTime{} = revoked.revoked_at
      assert {:error, :token_revoked} = Credentials.verify_api_key(token)

      assert {:ok, again} =
               Credentials.revoke_credential(ctx.owner, ctx.service.id, credential.id)

      assert again.revoked_at == revoked.revoked_at
      assert [entry] = audited("service_account_credential.revoked")
      assert entry["actor_id"] == ctx.user.id
      assert entry["resource_id"] == credential.id
      refute inspect(entry) =~ token
    end

    test "leaves the service account's other keys working", ctx do
      {old, old_token} = service_account_credential_fixture(ctx.service)
      {new, new_token} = service_account_credential_fixture(ctx.service)

      assert {:ok, _} = Credentials.revoke_credential(ctx.owner, ctx.service.id, old.id)
      assert {:error, :token_revoked} = Credentials.verify_api_key(old_token)
      assert {:ok, %{id: id}, _, _} = Credentials.verify_api_key(new_token)
      assert id == new.id
    end

    test "finds only the service account's own credentials", ctx do
      other = service_account_fixture(ctx.account)
      {credential, token} = service_account_credential_fixture(other)

      for id <- [credential.id, Ecto.UUID.generate(), "nope"] do
        assert {:error, :not_found} =
                 Credentials.revoke_credential(ctx.owner, ctx.service.id, id)
      end

      assert {:ok, _, _, _} = Credentials.verify_api_key(token)
    end

    test "retires the OAuth client and its tokens", ctx do
      %{client: client, token: token, credential: credential} =
        oauth_credential(ctx.service, ctx.user)

      assert {:ok, _} = Credentials.revoke_credential(ctx.owner, ctx.service.id, credential.id)
      assert Repo.get!(Client, client.id).supported_grant_types == []
      assert TokenResource.get_by_value(token).revoked_at
      assert {:error, _} = TokenStore.get([value: token], ["access_token"])
    end
  end

  describe "authority" do
    test "is the service's own permissions, read again on every check", ctx do
      scope = live_scope(ctx.service)
      assert Scope.external_service?(scope)
      assert scope.permissions == MapSet.new(["files:view", "files:upload"])
      refute scope.owner?
      assert {:ok, resolved} = Authorization.authorize(scope, "files:upload")
      assert resolved.account_user == nil
      assert {:error, :unauthorized} = Authorization.authorize(scope, "files:delete")
      assert Authorization.can?(scope, "files:view")

      {:ok, _} =
        ServiceAccounts.replace_permissions(ctx.owner, ctx.service.id, ["files:view"],
          lock_version: ctx.service.lock_version,
          reason: "narrow"
        )

      assert {:error, :unauthorized} = Authorization.authorize(scope, "files:upload")
      assert {:ok, _} = Authorization.authorize(scope, "files:view")
    end

    test "follows external_permissions live", ctx do
      scope = live_scope(ctx.service)
      configure(ServiceAccounts, external_permissions: ["files:view"])
      assert {:error, :unauthorized} = Authorization.authorize(scope, "files:upload")
      assert {:ok, _} = Authorization.authorize(scope, "files:view")
      assert live_scope(ctx.service).permissions == MapSet.new(["files:view"])
    end

    test "follows the account's allowed permissions live", ctx do
      scope = live_scope(ctx.service)
      assert scope.allowed_permissions == Catalog.names()

      {:ok, _} =
        Authorization.set_account_permissions(ctx.account, :custom, ["files:view"])

      assert live_scope(ctx.service).allowed_permissions == MapSet.new(["files:view"])
      assert {:ok, _} = Authorization.authorize(scope, "files:view")
      assert {:error, :unauthorized} = Authorization.authorize(scope, "files:upload")
    end

    test "stops at the account, and raises for an unknown permission", ctx do
      scope = live_scope(ctx.service)
      other = account_fixture()

      assert {:ok, _} =
               Authorization.authorize(scope, "files:view", %{account_id: ctx.account.id})

      assert {:error, :unauthorized} =
               Authorization.authorize(scope, "files:view", %{account_id: other.id})

      assert {:error, :unauthorized} =
               Authorization.authorize(%{scope | account: other}, "files:view")

      assert_raise ArgumentError, fn -> Authorization.authorize(scope, "nope:nope") end
    end

    test "is refused for a forged or mixed scope", ctx do
      scope = live_scope(ctx.service)
      other = service_account_fixture(ctx.account, permissions: ["files:delete"])

      for forged <- [
            %{scope | service_account: other},
            %{scope | user: ctx.user},
            %{scope | owner?: true},
            %{scope | execution: %{ref: {:test, "x"}}},
            put_in(scope.service_credential.id, Ecto.UUID.generate())
          ] do
        assert {:error, :unauthorized} = Authorization.authorize(forged, "files:view")
        assert {:error, :unauthorized} = Authorization.authorize(forged, "files:delete")

        assert {:error, :unauthorized} =
                 Authorization.permission_transaction(forged, "files:view", fn _ -> flunk() end)
      end
    end

    test "never reaches member-only or permission-changing entry points", ctx do
      scope = live_scope(ctx.service)

      assert {:error, :unauthorized} = Authorization.authorize_member(scope)

      assert {:error, :unauthorized} =
               Authorization.member_transaction(scope, fn _ -> flunk() end)

      assert {:error, :unauthorized} =
               Authorization.change_permissions(scope, "files:view", fn _ -> flunk() end)

      assert {:error, :unauthorized} = Accounts.create_admin_key(scope, %{name: "x"})
    end

    test "loaders may add assigns but not authority", ctx do
      configure(ServiceAccounts, loaders: [Loader])
      scope = live_scope(ctx.service)
      assert scope.assigns.loaded
      assert scope.user == nil
      refute scope.owner?
    end

    test "load_scope/3 refuses parts that do not belong together", ctx do
      {credential, _} = service_account_credential_fixture(ctx.service)
      other = service_account_fixture(ctx.account)

      assert {:ok, _} = Credentials.load_scope(ctx.service, ctx.account, credential)
      assert {:error, :unauthorized} = Credentials.load_scope(other, ctx.account, credential)

      assert {:error, :unauthorized} =
               Credentials.load_scope(ctx.service, account_fixture(), credential)

      assert {:error, :unauthorized} =
               Credentials.load_scope(ctx.service, ctx.account, %{credential | status: :revoked})
    end
  end

  test "service_transaction/2 runs only for a live credential", ctx do
    scope = live_scope(ctx.service)

    assert {:ok, :done} = Authorization.service_transaction(scope, fn _ -> {:ok, :done} end)

    assert {:error, :unauthorized} =
             Authorization.service_transaction(ctx.owner, fn _ -> flunk() end)

    {:ok, _} =
      Credentials.revoke_credential(ctx.owner, ctx.service.id, scope.service_credential.id)

    assert {:error, :unauthorized} = Authorization.service_transaction(scope, fn _ -> flunk() end)
  end

  test "internal and external effective permissions are separate lists", ctx do
    configure(ServiceAccounts,
      safe_permissions: ["files:view"],
      external_permissions: ["files:view", "files:upload"]
    )

    assert {:ok, service} = ServiceAccounts.fetch(ctx.owner, ctx.service.id)
    assert service.effective_permissions == ["files:view"]
    assert Enum.sort(service.external_effective_permissions) == ["files:upload", "files:view"]

    assert ServiceAccounts.delegable_permissions() == MapSet.new(["files:view", "files:upload"])

    opts = [lock_version: service.lock_version, reason: "stop"]
    assert {:ok, stopped} = ServiceAccounts.suspend(ctx.owner, service.id, opts)
    assert stopped.external_effective_permissions == []
  end

  describe "permission changes" do
    defp replace(ctx, names) do
      {:ok, service} = ServiceAccounts.fetch(ctx.owner, ctx.service.id)

      ServiceAccounts.replace_permissions(ctx.owner, service.id, names,
        lock_version: service.lock_version,
        reason: "change"
      )
    end

    defp last_event(ctx) do
      Repo.one!(
        from e in Event,
          where: e.service_account_id == ^ctx.service.id,
          order_by: [desc: e.inserted_at],
          limit: 1
      )
    end

    test "name what was added while a credential is live", ctx do
      enable_audit()
      service_account_credential_fixture(ctx.service)
      {:ok, _} = replace(ctx, ["files:view", "files:upload", "files:delete"])

      assert last_event(ctx).details["widened_permissions"] == ["files:delete"]

      assert [entry] =
               audited("service_account.permissions") ++
                 audited("service_account.permissions_changed")

      assert entry["metadata"]["widened_permissions"] == ["files:delete"]
    end

    test "say nothing of widening without a live credential or when narrowing", ctx do
      {:ok, _} = replace(ctx, ["files:view", "files:upload", "files:delete"])
      refute Map.has_key?(last_event(ctx).details, "widened_permissions")

      service_account_credential_fixture(ctx.service)
      {:ok, _} = replace(ctx, ["files:view"])
      refute Map.has_key?(last_event(ctx).details, "widened_permissions")
    end

    test "accept only permissions offered to service accounts", ctx do
      assert {:error, :unauthorized} = replace(ctx, ["files:manage"])
      assert {:error, :unauthorized} = replace(ctx, ["service_accounts:view"])
    end
  end

  describe "stopping" do
    test "suspending the service pauses its keys and revokes OAuth tokens", ctx do
      {credential, token} = service_account_credential_fixture(ctx.service)
      oauth = oauth_credential(ctx.service, ctx.user)
      other = oauth_access_fixture(ctx.user)

      {:ok, stopped} =
        ServiceAccounts.suspend(ctx.owner, ctx.service.id,
          lock_version: ctx.service.lock_version,
          reason: "pause"
        )

      assert {:error, :account_inactive} = Credentials.verify_api_key(token)
      assert Repo.reload!(credential).status == :active
      assert Repo.reload!(oauth.credential).status == :active
      assert TokenResource.get_by_value(oauth.token).revoked_at
      assert {:error, _} = TokenStore.get([value: oauth.token], ["access_token"])
      refute TokenResource.get_by_value(other.token).revoked_at

      {:ok, _} =
        ServiceAccounts.resume(ctx.owner, ctx.service.id,
          lock_version: stopped.lock_version,
          reason: "back"
        )

      assert {:ok, _, _, _} = Credentials.verify_api_key(token)
    end

    test "revoking the service retires everything", ctx do
      {credential, token} = service_account_credential_fixture(ctx.service)
      oauth = oauth_credential(ctx.service, ctx.user)

      {:ok, _} =
        ServiceAccounts.revoke(ctx.owner, ctx.service.id,
          lock_version: ctx.service.lock_version,
          reason: "gone"
        )

      for row <- [credential, oauth.credential] do
        row = Repo.reload!(row)
        assert row.status == :revoked
        assert row.revoked_at
        assert row.revoked_by_user_id == ctx.user.id
      end

      assert {:error, :token_revoked} = Credentials.verify_api_key(token)
      assert Repo.get!(Client, oauth.client.id).supported_grant_types == []
      assert TokenResource.get_by_value(oauth.token).revoked_at
      assert {:error, _} = TokenStore.get([value: oauth.token], ["access_token"])
    end

    test "suspending the account pauses keys until it is active again", ctx do
      {_, token} = service_account_credential_fixture(ctx.service)
      oauth = oauth_credential(ctx.service, ctx.user)

      {:ok, account} = Accounts.set_account_status(ctx.account, :suspended)
      assert {:error, :account_inactive} = Credentials.verify_api_key(token)
      assert TokenResource.get_by_value(oauth.token).revoked_at
      assert {:error, _} = TokenStore.get([value: oauth.token], ["access_token"])

      {:ok, _} = Accounts.set_account_status(account, :active)
      assert {:ok, _, _, _} = Credentials.verify_api_key(token)
      assert TokenResource.get_by_value(oauth.token).revoked_at
    end

    test "deleting the account deletes its clients and their tokens only", ctx do
      {credential, token} = service_account_credential_fixture(ctx.service)
      oauth = oauth_credential(ctx.service, ctx.user)
      other = oauth_access_fixture(ctx.user)

      assert {:ok, _} = Accounts.delete_account(ctx.owner, ctx.account)

      refute Repo.reload(credential)
      refute Repo.get(Client, oauth.client.id)
      refute TokenResource.get_by_value(oauth.token)
      assert {:error, _} = TokenStore.get([value: oauth.token], ["access_token"])
      assert {:error, :invalid_token} = Credentials.verify_api_key(token)
      assert Repo.get(Client, other.client.id)
      assert TokenResource.get_by_value(other.token)
    end

    test "cached tokens are dropped only after the transaction commits", ctx do
      oauth = oauth_credential(ctx.service, ctx.user)

      assert {:error, :undo} =
               Repo.transact(fn ->
                 Credentials.invalidate_oauth_tokens_for_clients([oauth.client.id])
                 assert TokenResource.get_by_value(oauth.token).revoked_at
                 assert {:ok, _} = TokenStore.get([value: oauth.token], ["access_token"])
                 {:error, :undo}
               end)

      refute TokenResource.get_by_value(oauth.token).revoked_at
      assert {:ok, _} = TokenStore.get([value: oauth.token], ["access_token"])
    end
  end

  test "the client of a service account never signs a person in", ctx do
    %{client: client} = oauth_credential(ctx.service, ctx.user)
    client = Repo.get!(Client, client.id)
    assert Oauth.identity_basis(client) == :service_account
    assert {:error, :invalid_client} = Oauth.resolve_client(client.id)
    refute Oauth.unique_identity?(client)
  end

  describe "locking" do
    test "a write holds its credential, and a later revocation stops the next write" do
      # Rows must be committed for a second connection to see them.
      Sandbox.unboxed_run(Repo, fn ->
        %{account: account, user: user} = member_with_template_role("owner")

        try do
          owner = account_scope_fixture(user, account)
          service = service_account_fixture(account, permissions: ["files:view"])
          scope = live_scope(service)
          id = scope.service_credential.id

          assert {:ok, :written} =
                   Authorization.permission_transaction(scope, "files:view", fn _ ->
                     assert {:error, %{postgres: %{code: :lock_not_available}}} =
                              other_connection(fn -> lock_row(id, "FOR UPDATE NOWAIT") end)

                     assert {:ok, %{num_rows: 1}} =
                              other_connection(fn -> lock_row(id, "FOR SHARE NOWAIT") end)

                     {:ok, :written}
                   end)

          assert {:ok, _} = Credentials.revoke_credential(owner, service.id, id)

          assert {:error, :unauthorized} =
                   Authorization.permission_transaction(scope, "files:view", fn _ -> flunk() end)
        after
          Repo.delete!(account)
          Repo.delete!(user)
        end
      end)
    end
  end

  defp lock_row(id, clause) do
    Repo.query("SELECT 1 FROM service_account_credentials WHERE id = $1 #{clause}", [
      Ecto.UUID.dump!(id)
    ])
  end

  defp other_connection(fun),
    do: Task.await(Task.async(fn -> Sandbox.unboxed_run(Repo, fun) end))
end
