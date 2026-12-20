defmodule GoodBaseWeb.ServiceAccountApiTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures, only: [account_scope_fixture: 2]

  alias GoodBase.Accounts.ServiceAccount
  alias GoodBase.{Authorization, Oauth, Repo, ServiceAccounts, TestEnv}
  alias GoodBase.ServiceAccounts.Credentials
  alias GoodBaseWeb.{ApiAccess, ApiSpec}

  defmodule ProbeController do
    use GoodBaseWeb, :controller
    use GoodBaseWeb.ApiAccess

    access(:members, scope: :read, permission: nil)
    access(:people, scope: :read, permission: "files:view", service_account: false)
    access(:everyone, scope: :read, permission: "files:view")

    def members(conn, _), do: json(conn, %{})
    def people(conn, _), do: json(conn, %{})
    def everyone(conn, _), do: json(conn, %{})
  end

  setup do
    account = account_fixture(%{name: "Acme Corp"})
    service = service_account_fixture(account, permissions: ["files:view"], name: "Export")
    %{account: account, service: service}
  end

  defp api(token),
    do: put_req_header(build_conn(), "authorization", "Bearer " <> token)

  defp me(token), do: token |> api() |> get("/api/v1/me")

  test "GET /me describes the service account and its key", ctx do
    {credential, token} =
      service_account_credential_fixture(ctx.service, scopes: ["api:read"], key_name: "CI")

    body = token |> me() |> json_response(200)
    OpenApiSpex.TestAssertions.assert_schema(body, "MeResponse", ApiSpec.spec())

    assert body["data"] == %{
             "principal_kind" => "service_account",
             "user" => nil,
             "service_account" => %{"id" => ctx.service.id, "name" => "Export"},
             "credential" => %{
               "kind" => "api_key",
               "id" => credential.id,
               "grant_id" => nil,
               "name" => "CI",
               "scopes" => ["api:read"],
               "expires_at" => DateTime.to_iso8601(credential.expires_at)
             },
             "account" => %{
               "id" => ctx.account.id,
               "name" => "Acme Corp",
               "slug" => ctx.account.slug,
               "time_zone" => "Etc/UTC"
             },
             "owner" => false,
             "permissions" => ["files:view"]
           }

    assert %DateTime{} = Repo.reload!(credential).last_used_at
  end

  test "GET /accounts returns only the bound account and refuses the account header", ctx do
    token = service_account_api_key_fixture(ctx.service)
    body = token |> api() |> get("/api/v1/accounts") |> json_response(200)
    OpenApiSpex.TestAssertions.assert_schema(body, "AccountListResponse", ApiSpec.spec())
    assert [%{"id" => id, "owner" => false}] = body["data"]
    assert id == ctx.account.id

    for path <- ["/api/v1/accounts", "/api/v1/me"] do
      assert token
             |> api()
             |> put_req_header("x-goodbase-account", ctx.account.slug)
             |> get(path)
             |> json_response(400)
    end
  end

  test "a revoked or expired key, a suspended service account and a suspended account get 401",
       ctx do
    {credential, token} = service_account_credential_fixture(ctx.service)
    assert token |> me() |> json_response(200)

    Repo.update!(Ecto.Changeset.change(ctx.service, status: :suspended))
    assert token |> me() |> json_response(401)

    Repo.update!(
      Ecto.Changeset.change(Repo.get!(ServiceAccount, ctx.service.id), status: :active)
    )

    assert token |> me() |> json_response(200)

    account = Repo.update!(Ecto.Changeset.change(ctx.account, status: :suspended))
    assert token |> me() |> json_response(401)
    Repo.update!(Ecto.Changeset.change(account, status: :active))
    assert token |> me() |> json_response(200)

    Repo.update!(
      Ecto.Changeset.change(credential, status: :revoked, revoked_at: DateTime.utc_now())
    )

    refused = me(token)
    assert json_response(refused, 401)
    assert [challenge] = get_resp_header(refused, "www-authenticate")
    assert challenge =~ ~s(error="invalid_token")

    past = DateTime.add(DateTime.utc_now(), -60)
    expired = service_account_api_key_fixture(ctx.service, expires_at: past)
    assert expired |> me() |> json_response(401)
  end

  test "a new key keeps working once the old one is revoked", ctx do
    user = user_fixture()
    account_user_fixture(user, ctx.account, :owner)
    owner = account_scope_fixture(user, ctx.account)
    {old, old_token} = service_account_credential_fixture(ctx.service)
    new_token = service_account_api_key_fixture(ctx.service)
    assert Enum.map([old_token, new_token], &me(&1).status) == [200, 200]

    {:ok, _} = Credentials.revoke_credential(owner, ctx.service.id, old.id)
    assert Enum.map([old_token, new_token], &me(&1).status) == [401, 200]
  end

  for {kind, table} <- [
        service: "service_account_credentials",
        admin: "admin_api_keys"
      ] do
    test "a failure to record the use of a key of kind #{kind} is 503 and nothing runs", ctx do
      {token, headers} =
        case unquote(kind) do
          :service ->
            {service_account_api_key_fixture(ctx.service), []}

          :admin ->
            {_, token} = admin_api_key_fixture(superadmin_fixture(), cross_account: true)
            {token, [{"x-goodbase-account", ctx.account.slug}]}
        end

      call = fn ->
        Enum.reduce(headers, api(token), fn {key, value}, conn ->
          put_req_header(conn, key, value)
        end)
        |> get("/api/v1/account/profile")
      end

      # Reading the credential still works; only the update fails.
      Repo.query!(
        "ALTER TABLE #{unquote(table)} ADD CONSTRAINT never_used CHECK (last_used_at IS NULL)"
      )

      conn = call.()
      assert json_response(conn, 503) == %{"errors" => %{"detail" => "Authorization unavailable"}}
      assert get_resp_header(conn, "www-authenticate") == []
      assert conn.halted
      refute Map.has_key?(conn.private, :phoenix_action)
    end
  end

  test "scope and permission are checked separately", ctx do
    write_only = service_account_api_key_fixture(ctx.service, scopes: ["api:write"])
    refused = write_only |> api() |> get("/api/v1/files")
    assert json_response(refused, 403)

    assert get_resp_header(refused, "www-authenticate") ==
             [~s|Bearer error="insufficient_scope", scope="api:read"|]

    token = service_account_api_key_fixture(ctx.service)
    assert token |> api() |> get("/api/v1/files") |> json_response(200)

    refused = token |> api() |> post("/api/v1/files", %{"filename" => "a.txt"})
    assert json_response(refused, 403)
    assert get_resp_header(refused, "www-authenticate") == []
  end

  test "permissions are limited live by the account and the installation", ctx do
    token = service_account_api_key_fixture(ctx.service)
    assert token |> api() |> get("/api/v1/files") |> json_response(200)

    {:ok, _} = Authorization.set_account_permissions(ctx.account, :custom, ["members:view"])
    assert token |> api() |> get("/api/v1/files") |> json_response(403)

    {:ok, _} = Authorization.set_account_permissions(ctx.account, :custom, ["files:view"])
    assert token |> api() |> get("/api/v1/files") |> json_response(200)

    TestEnv.put_env_on_exit(:goodbase, ServiceAccounts, external_permissions: ["files:upload"])
    assert token |> api() |> get("/api/v1/files") |> json_response(403)
  end

  describe "a token from /oauth/token" do
    @describetag :oauth

    setup ctx do
      user = user_fixture()
      account_user_fixture(user, ctx.account, :owner)
      %{owner: account_scope_fixture(user, ctx.account)}
    end

    defp oauth_client(ctx, scopes) do
      {:ok, credential, secret} =
        Credentials.create_oauth_client(ctx.owner, ctx.service.id, %{name: "CI", scopes: scopes})

      {credential, secret}
    end

    defp exchange({credential, secret}, scopes) do
      post(build_conn(), "/oauth/token", %{
        "grant_type" => "client_credentials",
        "client_id" => credential.oauth_client_id,
        "client_secret" => secret,
        "resource" => Oauth.api_url(),
        "scope" => Enum.join(scopes, " ")
      })
    end

    defp access_token(client, scopes),
      do: client |> exchange(scopes) |> json_response(200) |> Map.fetch!("access_token")

    defp answer(token, {method, path, params}, headers \\ []) do
      conn =
        Enum.reduce(headers, api(token), fn {name, value}, conn ->
          put_req_header(conn, name, value)
        end)

      conn = dispatch(conn, GoodBaseWeb.Endpoint, method, path, params)
      {conn.status, get_resp_header(conn, "www-authenticate"), json_response(conn, conn.status)}
    end

    for scopes <- [["api:read"], ["api:write"], ["api:read", "api:write"]] do
      test "answers like a key with #{Enum.join(scopes, " and ")}", ctx do
        scopes = unquote(scopes)
        key = service_account_api_key_fixture(ctx.service, scopes: scopes)
        client = oauth_client(ctx, ["api:read", "api:write", "mcp:read"])
        token = access_token(client, scopes)

        statuses =
          for request <- [
                {:get, "/api/v1/accounts", nil},
                {:get, "/api/v1/account/profile", nil},
                {:get, "/api/v1/account/openapi", nil},
                {:get, "/api/v1/files", nil},
                {:get, "/api/v1/files/#{Ecto.UUID.generate()}", nil},
                {:post, "/api/v1/files", %{"filename" => "a.txt"}}
              ] do
            answer = answer(token, request)
            assert answer == answer(key, request), inspect(request)
            elem(answer, 0)
          end

        read =
          if "api:read" in scopes, do: [200, 200, 200, 200, 404], else: List.duplicate(403, 5)

        assert statuses == read ++ [403]
      end
    end

    test "is described by GET /me like a key, under its own credential", ctx do
      {credential, _} = client = oauth_client(ctx, ["api:read", "api:write"])
      key = service_account_api_key_fixture(ctx.service, scopes: ["api:read"])
      body = client |> access_token(["api:read"]) |> me() |> json_response(200)
      OpenApiSpex.TestAssertions.assert_schema(body, "MeResponse", ApiSpec.spec())

      {described, rest} = Map.pop!(body["data"], "credential")

      assert rest ==
               key |> me() |> json_response(200) |> get_in(["data"]) |> Map.delete("credential")

      assert %{
               "kind" => "oauth_client",
               "name" => "CI",
               "grant_id" => nil,
               "scopes" => ["api:read"]
             } = described

      assert described["id"] == credential.id
    end

    test "writes with the service account's permission", ctx do
      service = service_account_fixture(ctx.account, permissions: ["files:upload"])

      token =
        %{ctx | service: service} |> oauth_client(["api:write"]) |> access_token(["api:write"])

      key = service_account_api_key_fixture(service, scopes: ["api:write"])

      params = fn ->
        path = Path.join(System.tmp_dir!(), "parity-#{System.unique_integer([:positive])}.txt")
        File.write!(path, "hello")
        on_exit(fn -> File.rm(path) end)
        %{"file" => %Plug.Upload{path: path, filename: "a.txt", content_type: "text/plain"}}
      end

      for token <- [token, key],
          do:
            assert({201, [], %{"data" => _}} = answer(token, {:post, "/api/v1/files", params.()}))
    end

    test "follows permission changes at once", ctx do
      token = ctx |> oauth_client(["api:read"]) |> access_token(["api:read"])
      files = {:get, "/api/v1/files", nil}
      assert {200, _, _} = answer(token, files)

      {:ok, _} = Authorization.set_account_permissions(ctx.account, :custom, ["members:view"])
      assert {403, _, _} = answer(token, files)
    end

    test "cannot name another account", ctx do
      token = ctx |> oauth_client(["api:read"]) |> access_token(["api:read"])
      key = service_account_api_key_fixture(ctx.service, scopes: ["api:read"])
      request = {:get, "/api/v1/account/profile", nil}

      for slug <- [ctx.account.slug, account_fixture().slug] do
        header = [{"x-goodbase-account", slug}]
        assert {400, _, _} = answer = answer(token, request, header)
        assert answer == answer(key, request, header)
      end
    end

    test "is refused once its credential or service account stops", ctx do
      {credential, _} = client = oauth_client(ctx, ["api:read"])
      other = oauth_client(ctx, ["api:read"])
      token = access_token(client, ["api:read"])
      other_token = access_token(other, ["api:read"])
      profile = {:get, "/api/v1/account/profile", nil}

      {:ok, _} = Credentials.revoke_credential(ctx.owner, ctx.service.id, credential.id)
      assert {401, [challenge], _} = answer(token, profile)
      assert challenge =~ ~s(error="invalid_token")
      assert client |> exchange(["api:read"]) |> json_response(401)
      assert {200, _, _} = answer(other_token, profile)

      Repo.update!(Ecto.Changeset.change(ctx.service, status: :suspended))
      assert {401, _, _} = answer(other_token, profile)
    end

    test "is refused where only people are allowed", ctx do
      scopes = ["api:read", "api:write"]
      {credential, _} = client = oauth_client(ctx, scopes)
      token = access_token(client, scopes)
      key = service_account_api_key_fixture(ctx.service, scopes: scopes)
      service = "/api/v1/service-accounts/#{ctx.service.id}"

      for {method, path} <- [
            {:get, "/api/v1/me/preferences"},
            {:patch, "/api/v1/me/preferences"},
            {:put, "/api/v1/me/push-devices/#{Ecto.UUID.generate()}"},
            {:post, "/api/v1/socket_token"},
            {:get, "/api/v1/account/settings"},
            {:patch, "/api/v1/account/settings"},
            {:get, "/api/v1/plugins"},
            {:get, "/api/v1/plugin-management"},
            {:post, "/api/v1/admin/account-profiles/query"},
            {:get, "/api/v1/service-accounts"},
            {:get, service},
            {:get, service <> "/credentials"},
            {:post, service <> "/credentials"},
            {:delete, service <> "/credentials/" <> credential.id}
          ] do
        request = {method, path, %{}}
        assert {403, _, _} = answer = answer(token, request), path
        assert answer == answer(key, request), path
      end

      assert Repo.reload!(credential).status == :active
    end
  end

  test "an action without a permission refuses service accounts unless it opts in", ctx do
    {:ok, %{scope: scope}} =
      ctx.service
      |> service_account_api_key_fixture()
      |> GoodBase.Credentials.authenticate_bearer(channel: :api)

    call = fn action ->
      build_conn()
      |> Phoenix.Controller.put_format("json")
      |> Plug.Conn.put_private(:phoenix_controller, ProbeController)
      |> Plug.Conn.put_private(:phoenix_action, action)
      |> Plug.Conn.assign(:current_scope, scope)
      |> ApiAccess.call([])
    end

    assert json_response(call.(:members), 403)
    assert json_response(call.(:people), 403)
    refute call.(:everyone).halted
  end

  test "its OpenAPI view lists only what it may call", ctx do
    paths = fn token ->
      token |> api() |> get("/api/v1/account/openapi") |> json_response(200) |> Map.get("paths")
    end

    read = paths.(service_account_api_key_fixture(ctx.service, scopes: ["api:read"]))
    assert %{"get" => _} = files = read["/api/v1/files"]
    refute Map.has_key?(files, "post")
    assert read["/api/v1/me"]["get"]
    assert read["/api/v1/account/profile"]["get"]

    for path <- [
          "/api/v1/me/preferences",
          "/api/v1/account/settings",
          "/api/v1/plugins",
          "/api/v1/plugin-management",
          "/api/v1/service-accounts"
        ],
        do: refute(Map.has_key?(read, path), path)

    bare = paths.(service_account_api_key_fixture(ctx.account))
    refute Map.has_key?(bare, "/api/v1/files")
  end

  test "the spec marks the operations that accept service accounts" do
    paths = ApiSpec.spec().paths
    access = fn path, verb -> Map.get(paths[path], verb).extensions["x-access"] end

    assert access.("/api/v1/accounts", :get)["service_account"]
    assert access.("/api/v1/files", :post)["service_account"]

    for {path, verb} <- [
          {"/api/v1/me/preferences", :get},
          {"/api/v1/account/settings", :get},
          {"/api/v1/account/settings", :patch},
          {"/api/v1/plugin-management", :get},
          {"/api/v1/admin/account-profiles/query", :post}
        ],
        do: refute(Map.has_key?(access.(path, verb), "service_account"), path)
  end
end
