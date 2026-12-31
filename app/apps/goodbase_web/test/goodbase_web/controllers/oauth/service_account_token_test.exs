defmodule GoodBaseWeb.Oauth.ServiceAccountTokenTest do
  use GoodBaseWeb.MCPCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Boruta.Ecto.{AccessTokens, Client, TokenStore}
  alias GoodBase.{Accounts, Authorization, Oauth, RateLimit, Repo, ServiceAccounts, TestEnv}
  alias GoodBase.Oauth.TokenResource

  @moduletag :oauth

  setup do
    %{account: account, user: user} = member_with_template_role("owner")
    service = service_account_fixture(account, permissions: ["files:view"])
    owner = account_scope_fixture(user, account)

    {:ok, credential, secret} =
      ServiceAccounts.Credentials.create_oauth_client(owner, service.id, %{
        name: "Export",
        scopes: ["api:read", "mcp:read"]
      })

    %{
      account: account,
      user: user,
      owner: owner,
      service: service,
      credential: credential,
      id: credential.oauth_client_id,
      secret: secret,
      mcp_url: Oauth.account_mcp_url(account.slug)
    }
  end

  defp params(ctx, overrides \\ %{}) do
    Map.merge(
      %{
        "grant_type" => "client_credentials",
        "client_id" => ctx.id,
        "client_secret" => ctx.secret,
        "resource" => Oauth.api_url(),
        "scope" => "api:read"
      },
      overrides
    )
  end

  defp ask(ctx, overrides \\ %{}, path \\ "/oauth/token"),
    do: post(build_conn(), path, params(ctx, overrides))

  defp token(ctx, overrides \\ %{}),
    do: ctx |> ask(overrides) |> json_response(200) |> Map.fetch!("access_token")

  defp mcp_token(ctx), do: token(ctx, %{"resource" => ctx.mcp_url, "scope" => "mcp:read"})

  defp basic(id, secret),
    do:
      put_req_header(build_conn(), "authorization", "Basic " <> Base.encode64("#{id}:#{secret}"))

  defp me(token) do
    build_conn() |> put_req_header("authorization", "Bearer " <> token) |> get("/api/v1/me")
  end

  defp whoami(ctx, token), do: post_mcp(build_conn(), ctx.account, token, call("whoami", 1))

  defp tokens(id), do: Repo.all(from(t in TokenResource, where: t.client_id == ^id))

  defp edit(row, changes), do: Repo.update!(Ecto.Changeset.change(Repo.reload!(row), changes))

  defp configure_oauth(entries) do
    config = Keyword.merge(Application.fetch_env!(:goodbase, Oauth), entries)
    TestEnv.put_env_on_exit(:goodbase, Oauth, config)
    :ok = Oauth.Provisioning.provision()
  end

  defp turn_mcp_off_for(account),
    do: {:ok, _} = Authorization.set_account_permissions(account, :custom, ["files:view"])

  defp turn_mcp_off do
    config = Application.get_env(:goodbase, GoodBase.MCP, [])
    TestEnv.put_env_on_exit(:goodbase, GoodBase.MCP, Keyword.put(config, :enabled, false))
  end

  defp introspector do
    id = Ecto.UUID.generate()
    secret = Base.url_encode64(:crypto.strong_rand_bytes(32))
    configure_oauth(introspection_client_id: id, introspection_client_secret: secret)

    fn
      {token, extra} ->
        post(basic(id, secret), "/oauth/introspect", Map.put(extra, "token", token))

      token ->
        post(basic(id, secret), "/oauth/introspect", %{"token" => token})
    end
  end

  defp revoke(id, secret, token) do
    post(build_conn(), "/oauth/revoke", %{
      "client_id" => id,
      "client_secret" => secret,
      "token" => token
    })
  end

  defp cache(token) do
    assert %{} = AccessTokens.get_by(value: token)
    assert {:ok, _} = TokenStore.get([value: token], ["access_token"])
  end

  describe "POST /oauth/token" do
    test "takes the secret in the body or in a Basic header", ctx do
      without = ctx |> params() |> Map.drop(["client_id", "client_secret"])

      for conn <- [
            ask(ctx),
            post(basic(ctx.id, ctx.secret), "/oauth/token", without),
            post(basic(ctx.id, ctx.secret), "/oauth/token", params(ctx))
          ] do
        body = json_response(conn, 200)
        assert get_resp_header(conn, "cache-control") == ["no-store"]

        assert %{"token_type" => "bearer", "scope" => "api:read", "expires_in" => 900} = body
        assert Map.keys(body) == ~w(access_token expires_in scope token_type)

        data = body["access_token"] |> me() |> json_response(200) |> Map.fetch!("data")
        assert data["principal_kind"] == "service_account"
        assert data["credential"]["kind"] == "oauth_client"
        assert data["credential"]["id"] == ctx.credential.id
        assert data["account"]["id"] == ctx.account.id
      end

      assert [_, _, _] = rows = tokens(ctx.id)
      assert Enum.all?(rows, &(&1.refresh_token == nil and &1.sub == nil))
    end

    test "an unknown client and every failed proof get one answer", ctx do
      library_secret = Repo.get!(Client, ctx.id).secret
      past = DateTime.add(DateTime.utc_now(), -1)

      refused = fn overrides ->
        conn = ask(ctx, overrides)
        {conn.status, conn.resp_body}
      end

      {401, body} = wrong = refused.(%{"client_secret" => "wrong"})
      assert %{"error" => "invalid_client"} = Jason.decode!(body)

      for overrides <- [
            %{"client_id" => Ecto.UUID.generate()},
            %{"client_secret" => library_secret},
            %{"client_secret" => ctx.credential.secret_hash},
            %{"client_secret" => ""}
          ] do
        assert refused.(overrides) == wrong
      end

      assert ctx
             |> params()
             |> Map.delete("client_secret")
             |> then(&post(build_conn(), "/oauth/token", &1))
             |> json_response(401)

      edit(ctx.credential, expires_at: past)
      assert refused.(%{}) == wrong
      edit(ctx.credential, expires_at: nil)
      orphan = oauth_client_fixture(metadata: %{"identity_basis" => "service_account"})
      assert refused.(%{"client_id" => orphan.id, "client_secret" => orphan.secret}) == wrong
      assert tokens(ctx.id) == [] and tokens(orphan.id) == []
    end

    test "scope must be given, known for the resource and held by the client", ctx do
      for scope <- [
            nil,
            "",
            "  ",
            "api:write",
            "api:read api:write",
            "mcp:read",
            "nope",
            ["api:read"]
          ] do
        assert %{"error" => "invalid_scope"} =
                 ctx |> ask(%{"scope" => scope}) |> json_response(400)
      end

      without = ctx |> params() |> Map.delete("scope")

      assert %{"error" => "invalid_scope"} =
               build_conn() |> post("/oauth/token", without) |> json_response(400)

      assert tokens(ctx.id) == []
    end

    test "resource must be the API or the account's own MCP endpoint", ctx do
      other = account_fixture()

      TestEnv.put_env_on_exit(
        :goodbase,
        GoodBase.MCP,
        Keyword.put(
          Application.get_env(:goodbase, GoodBase.MCP, []),
          :admin_server,
          GoodBase.MCP.DefaultAdminServer
        )
      )

      for resource <- [
            nil,
            "",
            Oauth.account_mcp_url(other.slug),
            Oauth.account_mcp_url("no-such-account"),
            Oauth.admin_mcp_url(),
            Oauth.api_url() <> "/",
            "https://elsewhere.example"
          ] do
        assert %{"error" => "invalid_target"} =
                 ctx
                 |> ask(%{"resource" => resource, "scope" => "mcp:read"})
                 |> json_response(400)
      end

      assert tokens(ctx.id) == []
      assert %{"result" => _} = ctx |> whoami(mcp_token(ctx)) |> json_response(200)
      assert ctx |> mcp_token() |> me() |> json_response(401)
      assert ctx |> whoami(token(ctx)) |> json_response(401)
    end

    test "the MCP endpoint is no valid resource while MCP is off", ctx do
      mcp = %{"resource" => ctx.mcp_url, "scope" => "mcp:read"}

      turn_mcp_off_for(ctx.account)
      assert %{"error" => "invalid_target"} = ctx |> ask(mcp) |> json_response(400)
      assert ctx |> ask() |> json_response(200)

      {:ok, _} = Authorization.set_account_permissions(ctx.account, :all, [])
      turn_mcp_off()
      assert %{"error" => "invalid_target"} = ctx |> ask(mcp) |> json_response(400)
      assert ctx |> ask() |> json_response(200)
    end

    test "a request_uri is never fetched", ctx do
      uri = "http://127.0.0.1:1/request"
      assert ctx |> ask(%{"request_uri" => uri}) |> json_response(200)

      assert build_conn()
             |> post("/oauth/token?request_uri=#{URI.encode_www_form(uri)}", params(ctx))
             |> json_response(200)
    end

    test "a missing or malformed client id is an invalid request", ctx do
      for id <- [nil, "nope", "a\0"] do
        assert %{"error" => "invalid_request"} =
                 ctx |> ask(%{"client_id" => id}) |> json_response(400)
      end
    end
  end

  describe "POST /accounts/:slug/oauth/token" do
    test "binds the token to the account's MCP endpoint", ctx do
      path = "/accounts/#{ctx.account.slug}/oauth/token"
      bound = ctx |> params(%{"scope" => "mcp:read"}) |> Map.delete("resource")
      issued = build_conn() |> post(path, bound) |> json_response(200)
      assert %{"result" => _} = ctx |> whoami(issued["access_token"]) |> json_response(200)
      assert issued["access_token"] |> me() |> json_response(401)

      assert %{"error" => "invalid_target"} = ctx |> ask(%{}, path) |> json_response(400)
    end

    test "refuses the client of another account", ctx do
      other = account_fixture()
      path = "/accounts/#{other.slug}/oauth/token"

      for resource <- [nil, ctx.mcp_url, Oauth.account_mcp_url(other.slug)] do
        assert %{"error" => "invalid_target"} =
                 ctx
                 |> ask(%{"resource" => resource, "scope" => "mcp:read"}, path)
                 |> json_response(400)
      end

      assert build_conn()
             |> post_mcp(other, mcp_token(ctx), call("whoami", 1))
             |> json_response(401)
    end

    test "the admin endpoint issues nothing to a service account", ctx do
      assert %{"error" => "invalid_target"} =
               ctx
               |> ask(%{"resource" => nil, "scope" => "mcp:read"}, "/admin/oauth/token")
               |> json_response(400)
    end
  end

  describe "stopping" do
    test "a suspended service account or account gets no token until it is back", ctx do
      check = introspector()
      api = token(ctx)
      mcp = mcp_token(ctx)

      for issued <- [api, mcp],
          do: assert(check.(issued) |> json_response(200) |> Map.get("active"))

      dead = fn ->
        assert api |> me() |> json_response(401)
        assert ctx |> whoami(mcp) |> json_response(401)

        for old <- [api, mcp],
            do: assert(check.(old) |> json_response(200) == %{"active" => false})
      end

      {:ok, stopped} =
        ServiceAccounts.suspend(ctx.owner, ctx.service.id,
          lock_version: ctx.service.lock_version,
          reason: "pause"
        )

      assert ctx |> ask() |> json_response(401)
      dead.()

      {:ok, _} =
        ServiceAccounts.resume(ctx.owner, ctx.service.id,
          lock_version: stopped.lock_version,
          reason: "back"
        )

      dead.()
      fresh = token(ctx)
      assert fresh |> me() |> json_response(200)

      {:ok, account} = Accounts.set_account_status(ctx.account, :suspended)
      assert ctx |> ask() |> json_response(401)
      assert fresh |> me() |> json_response(401)
      {:ok, _} = Accounts.set_account_status(account, :active)
      assert fresh |> me() |> json_response(401)
      assert ctx |> token() |> me() |> json_response(200)
    end

    test "a revoked or expired credential ends its tokens, even cached ones", ctx do
      check = introspector()
      issued = token(ctx)

      edit(ctx.credential, expires_at: DateTime.add(DateTime.utc_now(), -1))
      cache(issued)
      assert issued |> me() |> json_response(401)
      assert json_response(check.(issued), 200) == %{"active" => false}
      edit(ctx.credential, expires_at: nil)
      assert issued |> me() |> json_response(200)

      {:ok, _} =
        ServiceAccounts.Credentials.revoke_credential(
          ctx.owner,
          ctx.service.id,
          ctx.credential.id
        )

      assert ctx |> ask() |> json_response(401)
      refused = me(issued)
      assert json_response(refused, 401)
      assert [challenge] = get_resp_header(refused, "www-authenticate")
      assert challenge =~ ~s(error="invalid_token")
      assert json_response(check.(issued), 200) == %{"active" => false}
    end

    test "a second client keeps working when the first is revoked", ctx do
      {second, secret} = service_account_oauth_client_fixture(ctx.service)
      second_ctx = %{ctx | id: second.oauth_client_id, secret: secret}
      existing = token(second_ctx)

      {:ok, _} =
        ServiceAccounts.Credentials.revoke_credential(
          ctx.owner,
          ctx.service.id,
          ctx.credential.id
        )

      assert existing |> me() |> json_response(200)
      assert second_ctx |> token() |> me() |> json_response(200)
    end
  end

  describe "POST /oauth/introspect" do
    test "describes the service account and what the token may do now", ctx do
      check = introspector()
      edit(ctx.credential, scopes: ["api:read", "api:write"])
      issued = token(ctx, %{"scope" => "api:read api:write"})

      body = issued |> check.() |> json_response(200)
      assert_in_delta body["iat"], System.system_time(:second), 10
      assert_in_delta body["exp"] - body["iat"], 900, 1

      assert Map.drop(body, ["iat", "exp"]) == %{
               "active" => true,
               "client_id" => ctx.id,
               "scope" => "api:read api:write",
               "iss" => Oauth.issuer(),
               "aud" => Oauth.api_url(),
               "account_id" => ctx.account.id,
               "service_account_id" => ctx.service.id,
               "principal_kind" => "service_account"
             }

      edit(ctx.credential, scopes: ["api:read"])
      assert %{"active" => true, "scope" => "api:read"} = json_response(check.(issued), 200)
      edit(ctx.credential, scopes: ["mcp:read"])
      assert json_response(check.(issued), 200) == %{"active" => false}
    end

    test "a token revoked in the database is inactive while still cached", ctx do
      check = introspector()
      issued = token(ctx)
      cache(issued)

      Repo.update_all(from(t in TokenResource, where: t.value == ^issued),
        set: [revoked_at: DateTime.utc_now()]
      )

      assert {:ok, _} = TokenStore.get([value: issued], ["access_token"])
      assert json_response(check.(issued), 200) == %{"active" => false}
      assert issued |> me() |> json_response(401)
    end

    test "an MCP token is inactive while MCP is off, an API token is not", ctx do
      check = introspector()
      api = token(ctx)
      mcp = mcp_token(ctx)
      active = fn -> for t <- [api, mcp], do: json_response(check.(t), 200)["active"] end
      assert active.() == [true, true]

      turn_mcp_off_for(ctx.account)
      assert active.() == [true, false]
      assert json_response(check.(mcp), 200) == %{"active" => false}

      {:ok, _} = Authorization.set_account_permissions(ctx.account, :all, [])
      assert active.() == [true, true]

      turn_mcp_off()
      assert active.() == [true, false]
    end

    test "an old token that was deleted is inactive, even while still cached", ctx do
      check = introspector()
      [cached, uncached] = old = [token(ctx), token(ctx)]
      cache(cached)

      Repo.update_all(from(t in TokenResource, where: t.value in ^old),
        set: [expires_at: System.system_time(:second) - 90]
      )

      token(ctx)
      refute Enum.any?(tokens(ctx.id), &(&1.value in old))
      assert {:ok, _} = TokenStore.get([value: cached], ["access_token"])

      for token <- [cached, uncached] do
        assert json_response(check.(token), 200) == %{"active" => false}
        assert token |> me() |> json_response(401)
      end
    end

    test "a service account may not introspect", ctx do
      conn = post(basic(ctx.id, ctx.secret), "/oauth/introspect", %{"token" => token(ctx)})
      assert conn.status in [400, 401]
    end
  end

  describe "POST /oauth/revoke" do
    test "ends the client's own token, with either way to send the secret", ctx do
      check = introspector()
      first = token(ctx)
      second = token(ctx)
      cache(first)

      assert response(revoke(ctx.id, ctx.secret, first), 200)
      assert json_response(check.(first), 200) == %{"active" => false}
      assert first |> me() |> json_response(401)
      assert second |> me() |> json_response(200)

      conn = post(basic(ctx.id, ctx.secret), "/oauth/revoke", %{"token" => second})
      assert response(conn, 200)
      assert second |> me() |> json_response(401)
    end

    test "leaves other clients' tokens alone and does not tell them apart", ctx do
      check = introspector()
      {other, secret} = service_account_oauth_client_fixture(ctx.service)
      mine = token(ctx)
      person = oauth_access_token_fixture(ctx.user)

      for token <- [mine, person, "unknown"] do
        assert response(revoke(other.oauth_client_id, secret, token), 200) == ""
      end

      assert mine |> me() |> json_response(200)
      assert %{"active" => true} = json_response(check.(person), 200)
    end

    test "a public client cannot revoke a service account's token", ctx do
      public = oauth_client_fixture(public_revoke: true, supported_grant_types: ["revoke"])
      issued = token(ctx)

      assert build_conn()
             |> post("/oauth/revoke", %{"client_id" => public.id, "token" => issued})
             |> response(200)

      assert issued |> me() |> json_response(200)
    end

    test "a person's client must prove itself, and cannot revoke it either", ctx do
      other = oauth_client_fixture(confidential: true, supported_grant_types: ["revoke"])
      issued = token(ctx)

      for secret <- ["wrong", nil] do
        refused = revoke(other.id, secret, issued)
        assert %{"error" => "invalid_client"} = json_response(refused, 401)
        assert get_resp_header(refused, "www-authenticate") == [~s(Basic realm="oauth")]
      end

      assert response(revoke(other.id, other.secret, issued), 200) == ""
      assert issued |> me() |> json_response(200)
    end

    test "needs the client's secret", ctx do
      issued = token(ctx)
      refused = revoke(ctx.id, "wrong", issued)
      assert %{"error" => "invalid_client"} = json_response(refused, 401)

      for {id, secret} <- [
            {Ecto.UUID.generate(), ctx.secret},
            {ctx.id, Repo.get!(Client, ctx.id).secret},
            {ctx.id, nil}
          ] do
        conn = revoke(id, secret, issued)
        assert {conn.status, conn.resp_body} == {refused.status, refused.resp_body}
      end

      assert issued |> me() |> json_response(200)
    end
  end

  describe "the limit per client" do
    setup do
      TestEnv.put_env_on_exit(:goodbase, RateLimit,
        enabled: true,
        buckets: [oauth_token_client: [scale: 60_000, limit: 2]]
      )

      RateLimit.reset()
      on_exit(&RateLimit.reset/0)
    end

    defp ask_from(ctx, ip, overrides \\ %{}),
      do: post(%{build_conn() | remote_ip: ip}, "/oauth/token", params(ctx, overrides))

    test "stops guessing from one address without stopping the client", ctx do
      guesser = {203, 0, 113, 7}
      {other, _} = service_account_oauth_client_fixture(ctx.service)

      for id <- [ctx.id, String.upcase(ctx.id)] do
        guess = %{"client_id" => id, "client_secret" => "wrong"}
        assert ctx |> ask_from(guesser, guess) |> json_response(401)
      end

      denied = ask_from(ctx, guesser)
      assert %{"error" => "rate_limited"} = json_response(denied, 429)
      assert [_] = get_resp_header(denied, "retry-after")
      assert tokens(ctx.id) == []

      assert %{ctx | id: other.oauth_client_id} |> ask_from(guesser) |> json_response(401)
      assert ctx |> ask_from({203, 0, 113, 8}) |> json_response(200)
    end

    test "limits a client's tokens over all its addresses, and no other client's", ctx do
      {other, secret} = service_account_oauth_client_fixture(ctx.service)

      for last <- 1..2, do: assert(ctx |> ask_from({203, 0, 113, last}) |> json_response(200))

      denied = ask_from(ctx, {203, 0, 113, 3})
      assert %{"error" => "rate_limited"} = json_response(denied, 429)
      assert [_] = get_resp_header(denied, "retry-after")
      assert length(tokens(ctx.id)) == 2

      assert %{ctx | id: other.oauth_client_id, secret: secret}
             |> ask_from({203, 0, 113, 3})
             |> json_response(200)
    end
  end

  describe "request parameters an endpoint does not know" do
    defp jwt(claims) do
      Enum.map_join([%{"alg" => "none"}, claims], ".", fn part ->
        part |> Jason.encode!() |> Base.url_encode64(padding: false)
      end) <> ".signature"
    end

    defp assertion(claims) do
      type = "urn:ietf:params:oauth:client-assertion-type:jwt-bearer"
      %{"client_assertion_type" => type, "client_assertion" => claims}
    end

    test "do not stop a token from being revoked", ctx do
      for extra <- [
            %{"grant_type" => "client_credentials"},
            %{"response_type" => "code"},
            assertion(jwt(%{"iss" => ctx.id, "aud" => [Oauth.issuer()], "exp" => 1}))
          ] do
        issued = token(ctx)

        own = %{"client_id" => ctx.id, "client_secret" => ctx.secret, "token" => issued}
        conn = post(build_conn(), "/oauth/revoke", Map.merge(own, extra))

        assert response(conn, 200) == ""
        assert issued |> me() |> json_response(401)
      end
    end

    test "do not stop a token from being issued", ctx do
      claims = %{"iss" => ctx.id, "sub" => ctx.id, "aud" => [Oauth.issuer()], "exp" => 1}

      assert ctx |> ask(assertion(jwt(claims))) |> json_response(200)
      assert ctx |> ask(%{"response_type" => "code"}) |> json_response(200)

      forged = claims |> jwt() |> assertion() |> Map.put("client_secret", nil)
      assert ctx |> ask(forged) |> json_response(401)
    end

    test "do not stop introspection", ctx do
      check = introspector()
      issued = token(ctx)

      for extra <- [%{"grant_type" => "client_credentials"}, %{"response_type" => "code"}] do
        assert %{"active" => true} = {issued, extra} |> check.() |> json_response(200)
      end
    end

    test "never crash an endpoint", ctx do
      machine = %{
        id: Ecto.UUID.generate(),
        secret: "machine-test-secret",
        scopes: ["api:read"],
        resource: Oauth.api_url()
      }

      configure_oauth(confidential_clients: [machine])
      person = oauth_client_fixture()

      grants = [
        %{"grant_type" => "client_credentials"},
        %{"grant_type" => "password", "username" => "a", "password" => "b"},
        %{"grant_type" => "refresh_token", "refresh_token" => "x"},
        %{"grant_type" => "authorization_code", "code" => "x", "redirect_uri" => "x"}
      ]

      names = ~w(grant_type response_type request request_uri client_assertion client_id
        client_secret client_authentication token token_type_hint scope resource code
        refresh_token redirect_uri)

      odd =
        for(name <- names, value <- [["x"], %{"x" => "x"}], do: %{name => value}) ++
          for(type <- ["code", "token", "introspect"], do: %{"response_type" => type}) ++
          for(claims <- [[1], "x", %{"grant_type" => "x"}], do: %{"request" => jwt(claims)}) ++
          for claims <- [[1], %{"iss" => "x", "aud" => ["x"], "exp" => 1}, %{}] do
            assertion(jwt(claims))
          end ++ [assertion(["x"])]

      for {id, secret} <- [
            {ctx.id, ctx.secret},
            {machine.id, machine.secret},
            {person.id, person.secret}
          ],
          path <- ["/oauth/token", "/oauth/revoke", "/oauth/introspect"],
          grant <- grants,
          extra <- [%{} | odd],
          in_query? <- [false, true] do
        sent =
          Map.merge(grant, %{
            "client_id" => id,
            "client_secret" => secret,
            "token" => "unknown",
            "resource" => Oauth.api_url()
          })

        {path, sent} =
          if in_query?,
            do: {path <> "?" <> Plug.Conn.Query.encode(extra), sent},
            else: {path, Map.merge(sent, extra)}

        assert post(build_conn(), path, sent).status < 500
      end
    end

    test "a body no parser reads is an empty one", ctx do
      query = URI.encode_query(params(ctx))

      for path <- ["/oauth/token", "/oauth/revoke", "/oauth/introspect"],
          type <- ["text/plain", "application/octet-stream"] do
        send = fn path ->
          build_conn() |> put_req_header("content-type", type) |> post(path, "grant_type=x")
        end

        assert send.(path).status == 400
        assert send.(path <> "?" <> query).status in [200, 400, 401]
      end
    end

    test "a NUL byte is a bad request, not a database failure", ctx do
      person = oauth_client_fixture()

      for {path, name, grant} <- [
            {"/oauth/token", "code", "authorization_code"},
            {"/oauth/token", "refresh_token", "refresh_token"},
            {"/oauth/token", "client_id", "refresh_token"},
            {"/oauth/revoke", "token", "x"}
          ] do
        sent = %{
          "grant_type" => grant,
          "client_id" => person.id,
          "client_secret" => person.secret,
          "redirect_uri" => "https://example.com",
          name => "a\0b"
        }

        conn = post(build_conn(), path, sent)
        assert conn.status in [400, 401], "#{path} #{name}: #{conn.status}"
      end

      assert json_response(ask(ctx, %{"resource" => "a\0b"}), 400)["error"] == "invalid_target"
    end
  end

  test "every 401 names the scheme a client may use", ctx do
    check = introspector()
    unknown = Ecto.UUID.generate()

    for path <- ["/oauth/token", "/oauth/revoke", "/oauth/introspect"],
        id <- [ctx.id, unknown],
        conn <- [basic(id, "wrong"), build_conn()] do
      sent = params(ctx, %{"client_id" => id, "client_secret" => "wrong", "token" => "x"})
      conn = post(conn, path, sent)

      # The introspection endpoint first asks whether the client may introspect.
      unless path == "/oauth/introspect" and id == ctx.id do
        assert json_response(conn, 401)
        assert get_resp_header(conn, "www-authenticate") == [~s(Basic realm="oauth")]
      end
    end

    assert get_resp_header(check.("x"), "www-authenticate") == []
  end

  describe "other kinds of client" do
    test "a deploy-time machine client is never a service account, nor the reverse", ctx do
      machine = %{
        id: Ecto.UUID.generate(),
        secret: "machine-test-secret",
        scopes: ["api:read"],
        resource: Oauth.api_url()
      }

      configure_oauth(confidential_clients: [machine])

      issued = token(%{id: machine.id, secret: machine.secret})
      assert issued |> me() |> json_response(401)
      {_, secret} = service_account_oauth_client_fixture(ctx.service)

      for {id, secret} <- [{ctx.id, machine.secret}, {machine.id, secret}] do
        assert %{id: id, secret: secret} |> ask() |> json_response(401)
      end

      configure_oauth(confidential_clients: [])
      listed = %{machine | id: ctx.id, secret: "listed", scopes: ["api:read", "api:write"]}
      config = Application.fetch_env!(:goodbase, Oauth)

      TestEnv.put_env_on_exit(
        :goodbase,
        Oauth,
        Keyword.put(config, :confidential_clients, [listed])
      )

      assert ctx |> ask(%{"scope" => "api:write"}) |> json_response(400)
      assert ctx |> ask(%{"client_secret" => "listed"}) |> json_response(401)
    end

    test "a person's client cannot use this grant, with or without machine clients", ctx do
      client = oauth_client_fixture()

      machine = %{
        id: Ecto.UUID.generate(),
        secret: "s",
        scopes: ["api:read"],
        resource: Oauth.api_url()
      }

      for clients <- [[], [machine]] do
        configure_oauth(confidential_clients: clients)
        conn = ask(%{ctx | id: client.id, secret: client.secret})
        assert conn.status in [400, 401]
      end

      assert tokens(client.id) == []
    end

    test "a service account cannot use the grants of a person", ctx do
      for grant <- ["authorization_code", "refresh_token", "password"] do
        conn = ask(ctx, %{"grant_type" => grant, "code" => "x", "refresh_token" => "x"})
        assert conn.status in [400, 401]
      end

      person = oauth_access_fixture(ctx.user).token

      assert ask(ctx, %{"grant_type" => "refresh_token", "refresh_token" => person}).status ==
               400
    end
  end

  test "a failing database is temporarily unavailable, never a bad client or token", ctx do
    check = introspector()
    issued = token(ctx)

    Repo.transaction(fn ->
      # PostgreSQL refuses every query after an error inside a transaction.
      assert {:error, _} = Repo.query("SELECT * FROM no_such_table")

      log =
        capture_log(fn ->
          for conn <- [ask(ctx), revoke(ctx.id, ctx.secret, issued), check.(issued)] do
            assert %{"error" => "temporarily_unavailable"} = json_response(conn, 503)
          end

          assert issued |> me() |> json_response(503)
        end)

      refute log =~ ctx.secret
      refute log =~ issued
      Repo.rollback(:done)
    end)

    assert issued |> me() |> json_response(200)
  end

  test "metadata offers the grant where a service account can use it", ctx do
    for path <- [
          "/.well-known/oauth-authorization-server",
          "/.well-known/oauth-authorization-server/accounts/#{ctx.account.slug}/mcp"
        ] do
      body = build_conn() |> get(path) |> json_response(200)
      assert "client_credentials" in body["grant_types_supported"]
    end

    refute "client_credentials" in Oauth.admin_authorization_server_metadata()[
             "grant_types_supported"
           ]
  end
end
