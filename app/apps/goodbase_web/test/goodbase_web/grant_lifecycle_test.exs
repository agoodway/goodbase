defmodule GoodBaseWeb.GrantLifecycleTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBaseWeb.OauthFlow
  import Phoenix.LiveViewTest
  require Phoenix.ChannelTest
  @endpoint GoodBaseWeb.Endpoint
  alias GoodBase.{Accounts, Oauth, Repo}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Oauth.{Consent, GrantLifecycle, Grants, Provisioning, TokenResource}
  alias GoodBaseWeb.{ApiSocket, NotificationsChannel}

  @moduletag :oauth

  setup do
    :ok = Provisioning.provision()
    %{user: user_fixture()}
  end

  defp refresh(tokens, scope \\ nil) do
    params = %{
      "grant_type" => "refresh_token",
      "client_id" => Oauth.spa_client_id(),
      "resource" => Oauth.api_url(),
      "refresh_token" => tokens["refresh_token"]
    }

    post(
      build_conn(),
      "/oauth/token",
      if(scope, do: Map.put(params, "scope", scope), else: params)
    )
  end

  defp mint(tokens) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> tokens["access_token"])
    |> post("/api/v1/socket_token")
  end

  defp handshake(tokens), do: json_response(mint(tokens), 200)["data"]["token"]
  defp connect_token(token), do: Phoenix.ChannelTest.connect(ApiSocket, %{"token" => token})

  defp revoke(value, client \\ Oauth.spa_client_id()) do
    assert post(build_conn(), "/oauth/revoke", %{"client_id" => client, "token" => value}).status ==
             200
  end

  test "rotation preserves proof, reduction retires all earlier access and isolates another login",
       %{user: user} do
    a = api_token_response(user)
    Consent.revoke_for_client(Oauth.spa_client_id())
    b = api_token_response(user)
    signed = handshake(a)
    other = handshake(b)
    assert {:ok, socket} = connect_token(signed)
    proof = socket.assigns.oauth_proof
    assert {:ok, phone} = connect_token(other)
    refute phone.assigns.oauth_proof.grant_id == proof.grant_id
    topic = ApiSocket.id(socket)
    rotated = refresh(a) |> json_response(200)
    assert json_response(refresh(a), 400)["error"] == "invalid_grant"
    revoke(a["refresh_token"])
    revoke(rotated["access_token"], Oauth.client_id())
    same = refresh(rotated, "api:write api:read") |> json_response(200)
    assert {:ok, still} = connect_token(signed)
    assert still.assigns.oauth_proof == proof

    for bad <- ["api:unknown", "api:read mcp:read"] do
      assert json_response(refresh(same, bad), 400)["error"] == "invalid_scope"
    end

    refute_received %Phoenix.Socket.Broadcast{topic: ^topic}
    narrow = refresh(same, "api:write") |> json_response(200)
    assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
    assert :error = connect_token(signed)
    assert {:ok, _} = connect_token(other)
    assert mint(narrow).status == 403
    for old <- [a, rotated, same], do: assert(mint(old).status == 401)
    row = TokenResource.get_by_value(narrow["access_token"])
    assert row.api_grant_id == proof.grant_id
    assert row.api_grant_generation == 2
    assert json_response(refresh(narrow, "api:read api:write"), 400)["error"] == "invalid_scope"
    assert refresh(narrow).status == 200
    revoke(b["refresh_token"])
    assert :error = connect_token(other)
  end

  test "keeping read still replaces proof and expiry distinguishes mint from connect", %{
    user: user
  } do
    a = api_token_response(user)
    signed = handshake(a)
    read = refresh(a, "api:read") |> json_response(200)
    assert :error = connect_token(signed)
    fresh = handshake(read)
    assert {:ok, socket} = connect_token(fresh)
    proof = socket.assigns.oauth_proof
    assert proof.generation == 2
    assert {:error, :insufficient_scope} = GrantLifecycle.verify(proof, ["api:write"])

    assert :error =
             connect_token(
               ApiSocket.sign_token(%{
                 auth: :oauth,
                 user_id: user.id,
                 client_id: proof.client_id,
                 scopes: proof.scopes
               })
             )

    assert :error =
             connect_token(
               ApiSocket.sign_token(%{
                 v: 2,
                 auth: :oauth,
                 proof: %{proof | scopes: ["api:write"]}
               })
             )

    Repo.query!("UPDATE oauth_tokens SET expires_at=0 WHERE value=$1", [read["access_token"]])
    assert mint(read).status == 401
    assert {:ok, _} = connect_token(fresh)

    Repo.query!("UPDATE oauth_tokens SET api_refresh_deadline=0 WHERE value=$1", [
      read["access_token"]
    ])

    assert :error = connect_token(fresh)
    assert json_response(refresh(read), 400)["error"] == "invalid_grant"
  end

  test "disconnect fences pending approvals even before the first code", %{user: user} do
    conn = authorize(user, api_authorize_params())
    {:ok, view, _} = conn |> recycle() |> live("/oauth/consent")
    assert {:error, :not_found} = Grants.revoke_api(Scope.for_user(user), Oauth.spa_client_id())

    assert {:error, {:redirect, %{to: "/"}}} =
             view |> element("#oauth-consent-allow") |> render_click()

    refute Consent.get(user.id, Oauth.spa_client_id(), Oauth.api_url())
  end

  test "bulk revocation covers an unused code and does not cross owners", %{user: user} do
    other = user_fixture() |> api_token_response() |> handshake()
    {verifier, challenge} = pkce_pair()

    code =
      user
      |> authorize(api_authorize_params(%{"code_challenge" => challenge}))
      |> allow_consent()
      |> code_from_redirect()

    assert :ok = Grants.revoke_api(Scope.for_user(user), Oauth.spa_client_id())

    response =
      post(build_conn(), "/oauth/token", %{
        "grant_type" => "authorization_code",
        "code" => code,
        "redirect_uri" => Oauth.spa_redirect_uri(),
        "client_id" => Oauth.spa_client_id(),
        "code_verifier" => verifier,
        "resource" => Oauth.api_url()
      })

    assert json_response(response, 400)["error"] == "invalid_grant"
    assert {:ok, _} = connect_token(other)
  end

  test "authenticated introspection honors the exact access and refresh generation", %{user: user} do
    client = Ecto.UUID.generate()
    secret = Base.url_encode64(:crypto.strong_rand_bytes(32))

    config =
      Keyword.merge(Application.fetch_env!(:goodbase, Oauth),
        introspection_client_id: client,
        introspection_client_secret: secret
      )

    GoodBase.TestEnv.put_env_on_exit(:goodbase, Oauth, config)
    :ok = Provisioning.provision()

    inspect_token = fn value ->
      build_conn()
      |> put_req_header("authorization", "Basic " <> Base.encode64(client <> ":" <> secret))
      |> post("/oauth/introspect", %{"token" => value})
      |> json_response(200)
    end

    tokens = api_token_response(user)
    assert inspect_token.(tokens["access_token"])["active"]
    assert inspect_token.(tokens["refresh_token"])["active"]
    read = refresh(tokens, "api:read") |> json_response(200)
    refute inspect_token.(tokens["access_token"])["active"]
    refute inspect_token.(tokens["refresh_token"])["active"]
    assert inspect_token.(read["access_token"])["scope"] == "api:read"
  end

  test "only verified PKCE replay retires the issued generation", %{user: user} do
    {verifier, challenge} = pkce_pair()

    code =
      user
      |> authorize(api_authorize_params(%{"code_challenge" => challenge}))
      |> allow_consent()
      |> code_from_redirect()

    exchange = fn secret ->
      post(build_conn(), "/oauth/token", %{
        "grant_type" => "authorization_code",
        "code" => code,
        "redirect_uri" => Oauth.spa_redirect_uri(),
        "client_id" => Oauth.spa_client_id(),
        "code_verifier" => secret,
        "resource" => Oauth.api_url()
      })
    end

    signed = exchange.(verifier) |> json_response(200) |> handshake()
    assert exchange.(elem(pkce_pair(), 0)).status == 400
    assert {:ok, _} = connect_token(signed)
    assert exchange.(verifier).status == 400
    assert :error = connect_token(signed)
  end

  test "failed binding rolls back scope reduction and disconnect work", %{user: user} do
    tokens = api_token_response(user)
    signed = handshake(tokens)
    row = TokenResource.get_by_value(tokens["access_token"])

    assert {:error, :invalid_grant} =
             GrantLifecycle.exchange(
               row,
               :refresh,
               "api:read",
               fn -> %{access_token: "missing"} end,
               fn _ -> false end
             )

    assert {:ok, socket} = connect_token(signed)
    assert socket.assigns.oauth_proof.generation == 1

    assert %{rows: []} =
             Repo.query!("SELECT 1 FROM oauth_api_disconnects WHERE grant_id=$1", [
               Ecto.UUID.dump!(row.api_grant_id)
             ])

    assert refresh(tokens).status == 200
  end

  test "explicit ceiling retires only families above it", %{user: user} do
    wide = user |> api_token_response() |> handshake()
    Consent.revoke_for_client(Oauth.spa_client_id())
    narrow = user |> api_token_response(scope: "api:read") |> handshake()

    assert {:ok, :ok} =
             GrantLifecycle.reduce(Scope.for_user(user), Oauth.spa_client_id(), ["api:read"])

    assert :error = connect_token(wide)
    assert {:ok, _} = connect_token(narrow)
  end

  test "a missed broadcast cannot authorize a notification or another join", %{user: user} do
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    tokens = api_token_response(user)
    assert {:ok, socket} = connect_token(handshake(tokens))
    assert {:ok, _} = ApiSocket.authorize_account(socket, account.id, "members:view")
    stale = Phoenix.Socket.assign(socket, :account_id, account.id)
    revoke(tokens["access_token"])
    assert {:error, :not_found} = ApiSocket.authorize_account(socket, account.id, nil)

    assert {:stop, :normal, _} =
             NotificationsChannel.handle_info({:notification, "private"}, stale)
  end

  test "an open socket can never gain scopes from a later grant update", %{user: user} do
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    tokens = api_token_response(user, scope: "api:read")
    signed = handshake(tokens)
    assert {:ok, socket} = connect_token(signed)
    assert socket.assigns.scopes == ["api:read"]
    assert {:ok, _} = ApiSocket.authorize_account(socket, account.id, nil)

    grant = Repo.get!(GrantLifecycle, socket.assigns.oauth_proof.grant_id)
    Repo.update!(Ecto.Changeset.change(grant, scopes: ["api:read", "api:write"]))

    Repo.query!("UPDATE oauth_tokens SET scope='api:read api:write' WHERE value=$1", [
      tokens["access_token"]
    ])

    assert :error = connect_token(signed)
    assert {:error, :not_found} = ApiSocket.authorize_account(socket, account.id, nil)
  end

  test "service account keys work without OAuth and its grants, but open no socket" do
    config = Keyword.put(Application.fetch_env!(:goodbase, Oauth), :enabled, false)
    GoodBase.TestEnv.put_env_on_exit(:goodbase, Oauth, config)
    {key, raw} = service_account_credential_fixture(account_fixture(), scopes: ["api:read"])
    Repo.query!("ALTER TABLE oauth_api_grants RENAME TO grant_storage_offline")

    me = fn ->
      build_conn() |> put_req_header("authorization", "Bearer " <> raw) |> get("/api/v1/me")
    end

    assert json_response(me.(), 200)["data"]["credential"]["id"] == key.id
    assert mint(%{"access_token" => raw}).status == 403
    Repo.update!(Ecto.Changeset.change(key, scopes: ["api:write"]))
    assert me.().status == 403
  end

  test "owner deletion retires the grant before the user disappears", %{user: user} do
    signed = user |> api_token_response() |> handshake()
    assert {:ok, socket} = connect_token(signed)
    assert {:ok, _} = Accounts.delete_user(Scope.for_user(user), user)
    assert Repo.get!(GrantLifecycle, socket.assigns.oauth_proof.grant_id).revoked_at
    assert :error = connect_token(signed)
  end

  test "unbound legacy credentials lose authority and bulk withdrawal retires them", %{user: user} do
    tokens = api_token_response(user)
    signed = handshake(tokens)

    Repo.query!(
      "UPDATE oauth_tokens SET api_grant_id=NULL,api_grant_generation=NULL WHERE value=$1",
      [tokens["access_token"]]
    )

    assert :error = connect_token(signed)
    assert mint(tokens).status == 401
    assert json_response(refresh(tokens), 400)["error"] == "invalid_grant"
    assert :ok = Grants.revoke_api(Scope.for_user(user), Oauth.spa_client_id())
    assert TokenResource.get_by_value(tokens["access_token"]).revoked_at
  end

  test "polling recovers a nested withdrawal without publishing before commit", %{user: user} do
    tokens = api_token_response(user)
    signed = handshake(tokens)
    assert {:ok, socket} = connect_token(signed)
    topic = ApiSocket.id(socket)

    assert {:ok, :ok} =
             Repo.transaction(fn ->
               result = Grants.revoke_api(Scope.for_user(user), Oauth.spa_client_id())
               refute_received %Phoenix.Socket.Broadcast{topic: ^topic}
               result
             end)

    assert :error = connect_token(signed)
    GoodBaseWeb.OauthDisconnects.drain()
    assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
    GoodBaseWeb.OauthDisconnects.drain()
    refute_received %Phoenix.Socket.Broadcast{topic: ^topic}
  end
end
