defmodule GoodBaseWeb.Api.V1.ServiceAccountControllerTest do
  # The external permissions and the credential limit are read from app config.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.{AccountsFixtures, AuthorizationFixtures}
  import GoodBaseWeb.OauthFlow
  import OpenApiSpex.TestAssertions

  alias GoodBase.{Accounts, Oauth, Repo, ServiceAccounts, TestEnv}
  alias GoodBase.Accounts.ServiceAccount
  alias GoodBase.Oauth.Provisioning
  alias GoodBase.ServiceAccounts.{Credential, Credentials}
  alias GoodBaseWeb.Api.V1.ServiceAccountController
  alias GoodBaseWeb.ApiSpec
  alias OpenApiSpex.Operation

  @base "/api/v1/service-accounts"

  setup do
    owner = user_fixture()
    account = account_fixture()
    account_user_fixture(owner, account, :owner)

    %{owner: owner, account: account, token: oauth_access_token_fixture(owner)}
  end

  defp call(ctx, method, path, body \\ nil) do
    conn =
      build_conn()
      |> put_req_header("accept", "application/json")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> ctx.token)
      |> put_req_header("x-goodbase-account", ctx.account.slug)

    dispatch(conn, GoodBaseWeb.Endpoint, method, @base <> path, body && Jason.encode!(body))
  end

  defp data(conn, status, schema) do
    body = json_response(conn, status)
    assert_schema(body, schema, ApiSpec.spec())
    body["data"]
  end

  defp detail(conn, status) do
    body = json_response(conn, status)
    assert_schema(body, "ErrorResponse", ApiSpec.spec())
    body["errors"]["detail"]
  end

  defp errors(conn) do
    body = json_response(conn, 422)
    assert_schema(body, "ValidationErrorResponse", ApiSpec.spec())
    body["errors"]
  end

  defp as_member(ctx, permissions) do
    user = user_fixture()
    membership = account_user_fixture(user, ctx.account, nil)
    assign_role(membership, role_fixture(ctx.account, permissions: permissions))
    %{ctx | token: oauth_access_token_fixture(user)}
  end

  defp configure(entries) do
    current = Application.get_env(:goodbase, ServiceAccounts, [])
    TestEnv.put_env_on_exit(:goodbase, ServiceAccounts, Keyword.merge(current, entries))
  end

  defp change(service, extra \\ %{}),
    do: Map.merge(%{lock_version: service.lock_version, reason: "Testing"}, extra)

  defp key(extra \\ %{}) do
    Map.merge(
      %{name: "CI", scopes: ["api:read"], expires_at: DateTime.add(DateTime.utc_now(), 30, :day)},
      extra
    )
  end

  test "a person signed in with OAuth PKCE runs a service account's whole life", ctx do
    :ok = Provisioning.provision()
    ctx = %{ctx | token: api_access_token(ctx.owner, scope: "api:read api:write")}

    created =
      ctx
      |> call(:post, "", %{name: " Importer ", purpose: "Nightly import"})
      |> data(201, "ServiceAccountResponse")

    assert %{
             "name" => "Importer",
             "purpose" => "Nightly import",
             "status" => "active",
             "lock_version" => 1,
             "assigned_permissions" => [],
             "external_effective_permissions" => [],
             "daily_usd_cents" => nil
           } = created

    path = "/" <> created["id"]

    updated =
      ctx
      |> call(:patch, path, %{purpose: "Hourly import", lock_version: 1, reason: "New schedule"})
      |> data(200, "ServiceAccountResponse")

    assert %{"name" => "Importer", "purpose" => "Hourly import", "lock_version" => 2} = updated
    assert updated["reason"] == "New schedule"

    granted =
      ctx
      |> call(:put, path <> "/permissions", %{
        permissions: ["files:view", "files:upload"],
        lock_version: 2,
        reason: "Uploads results"
      })
      |> data(200, "ServiceAccountResponse")

    assert granted["assigned_permissions"] == ["files:upload", "files:view"]
    assert granted["external_effective_permissions"] == ["files:upload", "files:view"]
    # Internal executions have their own list, which offers none of these here.
    assert granted["effective_permissions"] == []

    assert ctx |> call(:get, path) |> data(200, "ServiceAccountResponse") == granted

    conn = call(ctx, :post, path <> "/credentials", key(%{scopes: ["api:read", "api:write"]}))
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]

    %{"credential" => credential, "token" => token} =
      data(conn, 201, "ServiceAccountCredentialCreatedResponse")

    assert %{
             "kind" => "api_key",
             "name" => "CI",
             "status" => "active",
             "scopes" => ["api:read", "api:write"],
             "last_used_at" => nil
           } = credential

    assert credential["created_by_user_id"] == ctx.owner.id
    assert String.starts_with?(token, credential["secret_prefix"])
    credential_id = credential["id"]
    assert {:ok, %{id: ^credential_id}, _, _} = Credentials.verify_api_key(token)

    listed = call(ctx, :get, path <> "/credentials")
    assert data(listed, 200, "ServiceAccountCredentialListResponse") == [credential]
    refute listed.resp_body =~ token
    refute listed.resp_body =~ Repo.get!(Credential, credential_id).secret_hash

    suspended =
      ctx
      |> call(:post, path <> "/suspend", %{lock_version: 3, reason: "Incident"})
      |> data(200, "ServiceAccountResponse")

    assert %{"status" => "suspended", "external_effective_permissions" => []} = suspended
    assert suspended["assigned_permissions"] == granted["assigned_permissions"]
    assert {:error, :account_inactive} = Credentials.verify_api_key(token)

    resumed =
      ctx
      |> call(:post, path <> "/resume", %{lock_version: 4, reason: "Resolved"})
      |> data(200, "ServiceAccountResponse")

    assert resumed["status"] == "active"
    assert {:ok, _, _, _} = Credentials.verify_api_key(token)

    for _ <- 1..2 do
      revoked =
        ctx
        |> call(:delete, path <> "/credentials/" <> credential_id)
        |> data(200, "ServiceAccountCredentialResponse")

      assert %{"status" => "revoked", "id" => ^credential_id} = revoked
      assert revoked["revoked_by_user_id"] == ctx.owner.id
    end

    assert {:error, :token_revoked} = Credentials.verify_api_key(token)

    retired =
      ctx
      |> call(:post, path <> "/revoke", %{lock_version: 5, reason: "Replaced"})
      |> data(200, "ServiceAccountResponse")

    assert %{"status" => "revoked", "assigned_permissions" => []} = retired
  end

  describe "listing" do
    test "pages in a stable order and stays inside the account", ctx do
      ids = for _ <- 1..3, do: service_account_fixture(ctx.account).id
      service_account_fixture(account_fixture())

      first = call(ctx, :get, "?limit=2")
      page = data(first, 200, "ServiceAccountListResponse")
      next = json_response(first, 200)["next_after"]
      assert next == List.last(page)["id"]

      second = call(ctx, :get, "?limit=2&after=" <> next)
      rest = data(second, 200, "ServiceAccountListResponse")
      assert json_response(second, 200)["next_after"] == nil
      assert Enum.map(page ++ rest, & &1["id"]) == Enum.sort(ids)
    end

    test "names the malformed parameter", ctx do
      for limit <- ~w(0 101 ten) do
        assert %{"limit" => ["is invalid"]} = ctx |> call(:get, "?limit=" <> limit) |> errors()
      end

      for query <- ["?after=nope", "?after[]=x"] do
        assert %{"after" => ["is invalid"]} = ctx |> call(:get, query) |> errors()
      end
    end
  end

  test "service accounts of another account and unknown ids are not found", ctx do
    foreign = service_account_fixture(account_fixture())
    {foreign_key, _} = service_account_credential_fixture(foreign)
    own = service_account_fixture(ctx.account)

    for id <- [foreign.id, Ecto.UUID.generate(), "nope"] do
      for {method, path, body} <- [
            {:get, "", nil},
            {:patch, "", change(foreign, %{name: "Taken"})},
            {:put, "/permissions", change(foreign, %{permissions: []})},
            {:post, "/suspend", change(foreign)},
            {:post, "/resume", change(foreign)},
            {:post, "/revoke", change(foreign)},
            {:get, "/credentials", nil},
            {:post, "/credentials", key()},
            {:delete, "/credentials/" <> foreign_key.id, nil}
          ] do
        assert ctx |> call(method, "/#{id}#{path}", body) |> detail(404)
      end
    end

    assert ctx |> call(:delete, "/#{own.id}/credentials/#{foreign_key.id}") |> detail(404)
    assert ctx |> call(:delete, "/#{own.id}/credentials/nope") |> detail(404)
    assert Repo.reload!(foreign_key).status == :active
  end

  describe "invalid changes" do
    setup ctx, do: %{service: service_account_fixture(ctx.account)}

    test "name the field", %{service: service} = ctx do
      path = "/" <> service.id

      assert %{"name" => _, "purpose" => _} = ctx |> call(:post, "", %{}) |> errors()

      assert %{"lock_version" => _} =
               ctx |> call(:post, path <> "/suspend", %{reason: "x"}) |> errors()

      assert %{"lock_version" => _} =
               ctx |> call(:patch, path, %{lock_version: "1", reason: "x"}) |> errors()

      for reason <- [nil, " ", 1, String.duplicate("x", 201)] do
        assert %{"reason" => _} =
                 ctx |> call(:patch, path, %{lock_version: 1, reason: reason}) |> errors()
      end

      blank = %{name: " ", purpose: ""}
      assert %{"name" => _, "purpose" => _} = ctx |> call(:post, "", blank) |> errors()

      assert %{"name" => _, "purpose" => _} =
               ctx |> call(:patch, path, change(service, blank)) |> errors()

      for names <- [nil, "files:view", [1]] do
        assert %{"permissions" => _} =
                 ctx
                 |> call(:put, path <> "/permissions", change(service, %{permissions: names}))
                 |> errors()
      end

      assert %{"name" => _, "scopes" => _, "expires_at" => _} =
               ctx |> call(:post, path <> "/credentials", %{}) |> errors()

      assert %{"scopes" => _, "expires_at" => _} =
               ctx
               |> call(
                 :post,
                 path <> "/credentials",
                 key(%{scopes: ["api:everything"], expires_at: "2020-01-01T00:00:00Z"})
               )
               |> errors()
    end

    test "refuse text that cannot be stored", %{service: service} = ctx do
      path = "/" <> service.id
      wide = String.duplicate("\u{1F468}\u200D\u{1F469}\u200D\u{1F467}\u200D\u{1F466}", 60)

      for name <- [wide, "a\0b"] do
        assert %{"name" => _} = ctx |> call(:post, "", %{name: name, purpose: "x"}) |> errors()

        assert %{"name" => _} =
                 ctx |> call(:post, path <> "/credentials", key(%{name: name})) |> errors()
      end

      assert %{"reason" => _} =
               ctx
               |> call(:post, path <> "/suspend", change(service, %{reason: "a\0b"}))
               |> errors()
    end

    test "accept a repeated permission and name a refused one once", %{service: service} = ctx do
      put = fn names ->
        call(ctx, :put, "/#{service.id}/permissions", change(service, %{permissions: names}))
      end

      assert %{"permissions" => [message]} =
               ["members:view", "members:view"] |> put.() |> errors()

      assert message == "cannot be given to a service account: members:view"

      granted = ["files:view", "files:view"] |> put.() |> data(200, "ServiceAccountResponse")
      assert granted["assigned_permissions"] == ["files:view"]
    end

    test "name a permission that service accounts cannot hold", %{service: service} = ctx do
      assert %{"permissions" => [message]} =
               ctx
               |> call(
                 :put,
                 "/#{service.id}/permissions",
                 change(service, %{permissions: ["files:view", "members:view"]})
               )
               |> errors()

      assert message =~ "members:view"
      refute message =~ "files:view"
    end

    test "conflict with a newer version or the current status", %{service: service} = ctx do
      path = "/" <> service.id

      assert ctx
             |> call(:patch, path, %{name: "Old", lock_version: 9, reason: "x"})
             |> detail(409) =~ "lock_version"

      assert ctx |> call(:post, path <> "/resume", change(service)) |> detail(409) =~ "status"

      ctx |> call(:post, path <> "/suspend", change(service)) |> json_response(200)

      assert ctx |> call(:post, path <> "/credentials", key()) |> detail(409) =~ "not active"
    end

    test "conflict with the credential limit", %{service: service} = ctx do
      configure(max_credentials_per_service: 1)
      path = "/#{service.id}/credentials"
      ctx |> call(:post, path, key()) |> json_response(201)
      assert ctx |> call(:post, path, key()) |> detail(409) =~ "Revoke"
    end
  end

  describe "permissions" do
    test "reading, managing and delegating are separate", ctx do
      service = service_account_fixture(ctx.account)
      path = "/" <> service.id

      none = as_member(ctx, [])
      for at <- ["", path, path <> "/credentials"], do: none |> call(:get, at) |> detail(403)

      viewer = as_member(ctx, ["service_accounts:view"])
      viewer |> call(:get, path) |> json_response(200)

      for {method, at, body} <- [
            {:post, "", %{name: "x", purpose: "y"}},
            {:patch, path, change(service, %{name: "x"})},
            {:put, path <> "/permissions", change(service, %{permissions: []})},
            {:post, path <> "/suspend", change(service)},
            {:post, path <> "/resume", change(service)},
            {:post, path <> "/revoke", change(service)},
            {:post, path <> "/credentials", key()},
            {:delete, path <> "/credentials/" <> Ecto.UUID.generate(), nil}
          ] do
        assert viewer |> call(method, at, body) |> detail(403)
      end

      manager = as_member(ctx, ["service_accounts:view", "service_accounts:manage"])

      manager
      |> call(:put, path <> "/permissions", change(service, %{permissions: []}))
      |> detail(403)

      assert {:ok, %{lock_version: 1}} =
               ServiceAccounts.fetch(account_scope_fixture(ctx.owner, ctx.account), service.id)
    end

    test "a manager is told why they cannot make a stronger key, grant or resume", ctx do
      manager =
        as_member(
          ctx,
          ~w(service_accounts:view service_accounts:manage service_accounts:delegate)
        )

      service = service_account_fixture(ctx.account, permissions: ["files:delete"])
      path = "/" <> service.id

      assert manager |> call(:post, path <> "/credentials", key()) |> detail(403) =~
               "every permission of this service account"

      assert manager
             |> call(
               :put,
               path <> "/permissions",
               change(service, %{permissions: ["files:delete", "files:upload"]})
             )
             |> detail(403) =~ "hold"

      assert manager
             |> call(:patch, path, change(service, %{daily_usd_cents: 100}))
             |> detail(403) =~ "spending:manage"

      paused =
        service_account_fixture(ctx.account, permissions: ["files:delete"], status: :suspended)

      assert manager |> call(:post, "/#{paused.id}/resume", change(paused)) |> detail(403) =~
               "every permission of this service account"

      assert {:ok, []} =
               Credentials.list_credentials(
                 account_scope_fixture(ctx.owner, ctx.account),
                 service.id
               )
    end

    test "a service account key is refused everywhere, its own account included", ctx do
      service = service_account_fixture(ctx.account, permissions: ["files:view"])
      {own_key, token} = service_account_credential_fixture(service)
      path = "/" <> service.id

      for {method, at, body} <- [
            {:get, "", nil},
            {:get, path, nil},
            {:get, path <> "/credentials", nil},
            {:post, "", %{name: "x", purpose: "y"}},
            {:patch, path, change(service, %{name: "x"})},
            {:put, path <> "/permissions", change(service, %{permissions: []})},
            {:post, path <> "/suspend", change(service)},
            {:post, path <> "/resume", change(service)},
            {:post, path <> "/revoke", change(service)},
            {:post, path <> "/credentials", key()},
            {:delete, path <> "/credentials/" <> own_key.id, nil}
          ] do
        conn =
          build_conn()
          |> put_req_header("accept", "application/json")
          |> put_req_header("content-type", "application/json")
          |> put_req_header("authorization", "Bearer " <> token)
          |> dispatch(GoodBaseWeb.Endpoint, method, @base <> at, body && Jason.encode!(body))

        assert detail(conn, 403) =~ "insufficient permissions"
      end

      assert {:ok, %{id: id}, %{lock_version: 1}, _} = Credentials.verify_api_key(token)
      assert id == own_key.id
      assert Repo.aggregate(ServiceAccount, :count) == 1
      assert Repo.aggregate(Credential, :count) == 1
    end

    test "the token's read and write scopes are both checked", ctx do
      read = %{ctx | token: oauth_access_token_fixture(ctx.owner, scopes: ["api:read"])}
      read |> call(:get, "") |> json_response(200)
      conn = call(read, :post, "", %{name: "x", purpose: "y"})
      assert detail(conn, 403)
      assert [challenge] = get_resp_header(conn, "www-authenticate")
      assert challenge =~ ~s(scope="api:write")

      write = %{ctx | token: oauth_access_token_fixture(ctx.owner, scopes: ["api:write"])}
      assert write |> call(:get, "") |> detail(403)
    end
  end

  test "the owner is told which permission keeps a service account from resuming", ctx do
    service =
      service_account_fixture(ctx.account, permissions: ["files:delete"], status: :suspended)

    configure(external_permissions: ["files:view"])
    path = "/" <> service.id

    message = ctx |> call(:post, path <> "/resume", change(service)) |> detail(409)
    assert message =~ "files:delete"
    assert message =~ "Replace its permissions"
  end

  test "a reason may hold 200 characters of any length in bytes", ctx do
    service = service_account_fixture(ctx.account)
    reason = String.duplicate("é", 200)

    assert %{"reason" => ^reason} =
             ctx
             |> call(:patch, "/" <> service.id, change(service, %{reason: reason, name: "New"}))
             |> data(200, "ServiceAccountResponse")
  end

  test "an uppercase id works on every route", ctx do
    service = service_account_fixture(ctx.account)
    {credential, _} = service_account_credential_fixture(service)
    upper = String.upcase(service.id)
    path = "/" <> upper

    assert ctx |> call(:get, path) |> data(200, "ServiceAccountResponse")
    assert ctx |> call(:get, path <> "/credentials") |> json_response(200)
    assert ctx |> call(:get, "?after=" <> upper) |> data(200, "ServiceAccountListResponse") == []
    assert ctx |> call(:post, path <> "/credentials", key()) |> json_response(201)

    assert ctx
           |> call(:delete, path <> "/credentials/" <> String.upcase(credential.id))
           |> json_response(200)

    assert ctx |> call(:post, path <> "/suspend", change(service)) |> json_response(200)
  end

  describe "a key's scopes stay within the token's" do
    setup ctx do
      added =
        for name <- ["reports:run", "mcp:reports"],
            do: %{name: name, label: name, targets: [:api, :service_credential]}

      config = Application.get_env(:goodbase, Oauth, [])
      scopes = Keyword.get(config, :scopes, []) ++ added
      TestEnv.put_env_on_exit(:goodbase, Oauth, Keyword.put(config, :scopes, scopes))

      %{service: service_account_fixture(ctx.account)}
    end

    for {held, allowed, refused} <- [
          {["api:read"], [], ["api:read", "api:write", "mcp:read", "mcp:write"]},
          {["api:write"], ["api:write", "mcp:write"],
           ["api:read", "mcp:read", "reports:run", "mcp:reports"]},
          {["api:read", "api:write"], ["api:read", "api:write", "mcp:read", "mcp:write"],
           ["reports:run", "mcp:reports"]},
          {["api:write", "reports:run"], ["api:write", "mcp:write", "reports:run"],
           ["api:read", "mcp:read"]}
        ] do
      test "for a token with #{Enum.join(held, " and ")}", %{service: service} = ctx do
        ctx = %{ctx | token: oauth_access_token_fixture(ctx.owner, scopes: unquote(held))}
        path = "/#{service.id}/credentials"

        for scope <- unquote(allowed) do
          created = ctx |> call(:post, path, key(%{scopes: [scope]})) |> json_response(201)
          assert created["data"]["credential"]["scopes"] == [scope]
        end

        for scope <- unquote(refused) do
          message = ctx |> call(:post, path, key(%{scopes: [scope]})) |> detail(403)
          # A token without api:write is refused by the route itself.
          if "api:write" in unquote(held), do: assert(message =~ scope)
        end

        assert {:ok, stored} =
                 Credentials.list_credentials(
                   account_scope_fixture(ctx.owner, ctx.account),
                   service.id
                 )

        assert length(stored) == length(unquote(allowed))
      end
    end

    test "and a mixed request names only the scopes that are not covered",
         %{service: service} = ctx do
      ctx = %{ctx | token: oauth_access_token_fixture(ctx.owner, scopes: ["api:write"])}

      message =
        ctx
        |> call(
          :post,
          "/#{service.id}/credentials",
          key(%{scopes: ["api:write", "api:read", "mcp:read"]})
        )
        |> detail(403)

      assert message =~ "api:read, mcp:read"
      refute message =~ "api:write"

      assert {:ok, []} =
               Credentials.list_credentials(
                 account_scope_fixture(ctx.owner, ctx.account),
                 service.id
               )
    end
  end

  describe "OAuth clients" do
    setup ctx do
      :ok = Provisioning.provision()

      %{
        service: service_account_fixture(ctx.account, permissions: ["files:view"]),
        token: api_access_token(ctx.owner, scope: "api:read api:write")
      }
    end

    defp client(extra \\ %{}),
      do: Map.merge(%{kind: "oauth_client", name: "Export", scopes: ["api:read"]}, extra)

    defp exchange(id, secret) do
      post(build_conn(), "/oauth/token", %{
        "grant_type" => "client_credentials",
        "client_id" => id,
        "client_secret" => secret,
        "resource" => Oauth.api_url(),
        "scope" => "api:read"
      })
    end

    defp me(token) do
      build_conn() |> put_req_header("authorization", "Bearer " <> token) |> get("/api/v1/me")
    end

    test "are created, listed and revoked like keys, and show their secret once",
         %{service: service} = ctx do
      path = "/#{service.id}/credentials"
      conn = call(ctx, :post, path, client())
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      created = data(conn, 201, "ServiceAccountCredentialCreatedResponse")

      assert Map.keys(created) == ~w(client_id client_secret credential)
      %{"client_id" => id, "client_secret" => secret, "credential" => credential} = created

      assert %{
               "kind" => "oauth_client",
               "name" => "Export",
               "scopes" => ["api:read"],
               "oauth_client_id" => ^id,
               "expires_at" => nil,
               "status" => "active"
             } = credential

      assert String.starts_with?(secret, credential["secret_prefix"])
      assert credential["secret_prefix"] != secret

      %{"token" => key, "credential" => key_credential} =
        ctx |> call(:post, path, key()) |> data(201, "ServiceAccountCredentialCreatedResponse")

      access = id |> exchange(secret) |> json_response(200) |> Map.fetch!("access_token")

      assert (access |> me() |> json_response(200))["data"]["credential"]["id"] ==
               credential["id"]

      listed = call(ctx, :get, path)

      assert listed
             |> data(200, "ServiceAccountCredentialListResponse")
             |> Enum.map(&{&1["kind"], &1["id"], &1["oauth_client_id"]}) == [
               {"api_key", key_credential["id"], nil},
               {"oauth_client", credential["id"], id}
             ]

      revoked = call(ctx, :delete, path <> "/" <> credential["id"])

      assert %{"status" => "revoked", "kind" => "oauth_client"} =
               data(revoked, 200, "ServiceAccountCredentialResponse")

      hash = Repo.get!(Credential, credential["id"]).secret_hash

      for body <- [listed.resp_body, revoked.resp_body],
          hidden <- [secret, hash],
          do: refute(body =~ hidden)

      assert json_response(me(access), 401)
      assert json_response(exchange(id, secret), 401)["error"] == "invalid_client"
      assert json_response(me(key), 200)
    end

    test "the kind defaults to an API key and an unknown one is refused",
         %{service: service} = ctx do
      path = "/#{service.id}/credentials"

      for kind <- ["password", "API_KEY", "", nil, 1, ["api_key"], %{}] do
        assert %{"kind" => ["must be api_key or oauth_client"]} =
                 ctx |> call(:post, path, key(%{kind: kind})) |> errors()
      end

      for attrs <- [%{}, %{kind: "api_key"}] do
        assert %{"expires_at" => _} =
                 ctx |> call(:post, path, Map.delete(key(attrs), :expires_at)) |> errors()
      end

      assert Repo.aggregate(Credential, :count) == 0

      for attrs <- [key(), key(%{kind: "api_key"})] do
        created =
          ctx |> call(:post, path, attrs) |> data(201, "ServiceAccountCredentialCreatedResponse")

        assert Map.keys(created) == ~w(credential token)
        assert created["credential"]["kind"] == "api_key"
      end
    end

    test "take an optional expiry and name an invalid field", %{service: service} = ctx do
      path = "/#{service.id}/credentials"
      at = DateTime.add(DateTime.utc_now(), 30, :day)

      created =
        ctx
        |> call(:post, path, client(%{expires_at: at}))
        |> data(201, "ServiceAccountCredentialCreatedResponse")

      assert %{"kind" => "oauth_client", "expires_at" => expires_at} = created["credential"]
      assert expires_at == DateTime.to_iso8601(at)

      invalid = %{name: " ", scopes: ["api:everything"], expires_at: "2020-01-01T00:00:00Z"}

      assert %{"name" => _, "scopes" => _, "expires_at" => _} =
               ctx |> call(:post, path, client(invalid)) |> errors()

      assert Repo.aggregate(Credential, :count) == 1
    end

    test "cannot reach further than the caller's token or permissions",
         %{service: service} = ctx do
      path = "/#{service.id}/credentials"
      write = %{ctx | token: oauth_access_token_fixture(ctx.owner, scopes: ["api:write"])}

      message =
        write
        |> call(:post, path, client(%{scopes: ["api:write", "api:read", "mcp:read"]}))
        |> detail(403)

      assert message =~ "api:read, mcp:read"

      manager = as_member(ctx, ["service_accounts:manage"])

      assert manager |> call(:post, path, client()) |> detail(403) =~
               "every permission of this service account"

      assert Repo.aggregate(Credential, :count) == 0
    end

    test "conflict with the shared credential limit and an inactive service account",
         %{service: service} = ctx do
      configure(max_credentials_per_service: 1)
      path = "/#{service.id}/credentials"
      ctx |> call(:post, path, key()) |> json_response(201)
      assert ctx |> call(:post, path, client()) |> detail(409) =~ "Revoke"

      paused = service_account_fixture(ctx.account, status: :suspended)

      assert ctx |> call(:post, "/#{paused.id}/credentials", client()) |> detail(409) =~
               "not active"
    end

    test "are not created while OAuth is turned off", %{service: service} = ctx do
      path = "/#{service.id}/credentials"
      assigns = call(ctx, :get, path).assigns
      config = Application.get_env(:goodbase, Oauth, [])
      TestEnv.put_env_on_exit(:goodbase, Oauth, Keyword.put(config, :enabled, false))

      # The caller's own token stops too, so only a request that was already
      # past that check gets as far as the action.
      assert json_response(call(ctx, :post, path, client()), 401)

      create = fn attrs ->
        params = attrs |> Map.put(:id, service.id) |> Jason.encode!() |> Jason.decode!()

        ServiceAccountController.create_credential(
          %{build_conn() | assigns: assigns},
          params
        )
      end

      assert client() |> create.() |> detail(409) =~ "OAuth is turned off"
      assert Repo.aggregate(Credential, :count) == 0
      assert key() |> create.() |> json_response(201)
    end
  end

  test "an owner sets and clears the daily cap", ctx do
    service = service_account_fixture(ctx.account)

    capped =
      ctx
      |> call(:patch, "/" <> service.id, change(service, %{daily_usd_cents: 250}))
      |> data(200, "ServiceAccountResponse")

    assert capped["daily_usd_cents"] == 250

    cleared =
      ctx
      |> call(:patch, "/" <> service.id, %{
        daily_usd_cents: nil,
        lock_version: capped["lock_version"],
        reason: "x"
      })
      |> data(200, "ServiceAccountResponse")

    assert cleared["daily_usd_cents"] == nil
  end

  test "an admin API key is refused on every service account route", ctx do
    service = service_account_fixture(ctx.account)
    {credential, _} = service_account_credential_fixture(service)
    {_admin_key, admin_token} = admin_api_key_fixture(cross_account: true)
    admin_ctx = %{ctx | token: admin_token}
    path = "/" <> service.id

    for {method, at, body} <- [
          {:get, "", nil},
          {:get, path, nil},
          {:get, path <> "/credentials", nil},
          {:post, "", %{name: "x", purpose: "y"}},
          {:patch, path, change(service, %{name: "x"})},
          {:put, path <> "/permissions", change(service, %{permissions: []})},
          {:post, path <> "/suspend", change(service)},
          {:post, path <> "/resume", change(service)},
          {:post, path <> "/revoke", change(service)},
          {:post, path <> "/credentials", key()},
          {:delete, path <> "/credentials/" <> credential.id, nil}
        ] do
      assert admin_ctx |> call(method, at, body) |> detail(403) =~ "insufficient permissions"
    end

    assert Repo.aggregate(ServiceAccount, :count) == 1
    assert Repo.reload!(credential).status == :active
  end

  test "a person who left the account gets no answer about it", ctx do
    membership = Accounts.get_account_user(ctx.owner, ctx.account)
    Repo.delete!(membership)
    assert ctx |> call(:get, "") |> detail(404)
  end

  test "the OpenAPI document describes every operation" do
    paths = ApiSpec.spec(:upstream).paths

    operations =
      for {"/api/v1/service-accounts" <> _ = path, item} <- paths,
          {verb, %Operation{} = operation} <- Map.from_struct(item),
          do: {{verb, path}, operation}

    assert length(operations) == 11

    for {{verb, path}, operation} <- operations do
      at = "#{verb} #{path}"
      assert operation.summary, at
      assert operation.extensions["x-goodbase"], at
      assert "service_accounts:" <> _ = operation.extensions["x-access"]["permission"]
      assert operation.responses[401] && operation.responses[403], at

      names = for parameter <- operation.parameters, parameter.in == :path, do: parameter.name

      assert Enum.sort(Enum.map(names, &to_string/1)) ==
               ~r/{(\w+)}/ |> Regex.scan(path) |> Enum.map(&List.last/1) |> Enum.sort()
    end

    # The one response that carries a secret must never be cached by a client.
    {_, create} =
      Enum.find(
        operations,
        &match?({{:post, "/api/v1/service-accounts/{id}/credentials"}, _}, &1)
      )

    assert create.extensions["x-goodbase"] == %{kind: "action", cache: %{persist: false}}
  end

  test "the OpenAPI document describes a new credential of either kind" do
    schema = fn value, name ->
      OpenApiSpex.cast_value(value, ApiSpec.spec().components.schemas[name], ApiSpec.spec())
    end

    request = &schema.(&1, "ServiceAccountCredentialCreateRequest")
    expires_at = "2100-01-01T00:00:00Z"
    attrs = %{"name" => "CI", "scopes" => ["api:read"]}

    # The schema cannot say that an API key needs an expiry; the server does.
    for valid <- [
          attrs,
          Map.put(attrs, "expires_at", expires_at),
          Map.merge(attrs, %{"kind" => "api_key", "expires_at" => expires_at}),
          Map.put(attrs, "kind", "oauth_client"),
          Map.merge(attrs, %{"kind" => "oauth_client", "expires_at" => expires_at})
        ],
        do: assert({:ok, _} = request.(valid))

    for invalid <- [%{"kind" => "oauth_client"}, Map.put(attrs, "kind", "password")],
        do: assert({:error, _} = request.(invalid))
  end
end
