defmodule GoodBase.Realtime.OAuthChangesTest do
  use GoodBaseWeb.ConnCase, async: false
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBaseWeb.OauthFlow
  import Phoenix.ChannelTest
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Oauth, Realtime, Repo, TestEnv}
  alias GoodBase.Realtime.TestSocket
  alias GoodBaseWeb.{ApiSocket, AppChannel}

  @moduletag :oauth
  unless Oauth.enabled?(), do: @moduletag(skip: "OAuth disabled")

  setup do
    :ok = Oauth.Provisioning.provision()
    channels = Application.get_env(:goodbase_web, :api_channels, %{}) |> Map.new()

    TestEnv.put_env_on_exit(
      :goodbase_web,
      :api_channels,
      Map.put(channels, "changes", Realtime.ChangesChannel)
    )

    TestEnv.put_env_on_exit(:goodbase_realtime, :resources, resources())
    TestEnv.put_env_on_exit(:goodbase_realtime, :batch_ms, 30_000)
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    tokens = api_token_response(user)
    signed = handshake(tokens)
    {:ok, socket} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => signed})

    %{
      user: user,
      id: account.id,
      tokens: tokens,
      signed: signed,
      socket: socket,
      topic: "app:changes:#{account.slug}:members",
      params: %{"v" => 1, "account_id" => account.id}
    }
  end

  defp resources(opts \\ []),
    do: [members: [permission: "members:view", audience: :account] ++ opts]

  defp mint(tokens) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> tokens["access_token"])
    |> post("/api/v1/socket_token")
  end

  defp handshake(tokens), do: json_response(mint(tokens), 200)["data"]["token"]

  defp rotate(tokens, scope) do
    post(build_conn(), "/oauth/token", %{
      "grant_type" => "refresh_token",
      "client_id" => Oauth.spa_client_id(),
      "resource" => Oauth.api_url(),
      "refresh_token" => tokens["refresh_token"],
      "scope" => scope
    })
    |> json_response(200)
  end

  defp subscribe(c, socket), do: subscribe_and_join(socket, AppChannel, c.topic, c.params)

  test "parallel grants share one topic budget per user", c do
    TestEnv.put_env_on_exit(:goodbase_realtime, :max_topics, 1)
    Oauth.Consent.revoke_for_client(Oauth.spa_client_id())
    signed = handshake(api_token_response(c.user))
    {:ok, phone} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => signed})
    refute ApiSocket.id(phone) == ApiSocket.id(c.socket)
    assert {:ok, _, _} = subscribe(c, c.socket)

    for socket <- [c.socket, phone] do
      assert {:error, %{reason: "throttled", retry_after_ms: 60_000}} = subscribe(c, socket)
    end

    peer = user_fixture()
    account_user_fixture(peer, GoodBase.Accounts.get_account(c.id), :member)

    {:ok, other} =
      Phoenix.ChannelTest.connect(ApiSocket, %{"token" => handshake(api_token_response(peer))})

    assert {:ok, _, _} = subscribe(c, other)
  end

  test "a lost disconnect cannot release a queued hint or borrow a parallel grant", c do
    Oauth.Consent.revoke_for_client(Oauth.spa_client_id())
    other = handshake(api_token_response(c.user))
    assert {:ok, phone} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => other})
    refute ApiSocket.id(phone) == ApiSocket.id(c.socket)
    Application.put_env(:goodbase_realtime, :batch_ms, 250)
    assert {:ok, %{v: 1}, s} = subscribe(c, c.socket)
    Phoenix.PubSub.unsubscribe(GoodBase.PubSub, ApiSocket.id(s))
    :ok = Realtime.invalidate(c.id, "members")
    :sys.get_state(s.channel_pid)
    :sys.suspend(s.channel_pid)
    write = rotate(c.tokens, "api:write")
    assert mint(write).status == 403
    assert :error = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => c.signed})
    assert {:error, %{reason: "not_found"}} = subscribe(c, c.socket)
    :sys.resume(s.channel_pid)
    assert_push("access_revoked", %{v: 1}, 2000)
    refute_push("invalidate", _)
    assert {:ok, _, live} = subscribe(c, phone)
    send(live.channel_pid, {:permissions_changed, c.id})
    assert_push("invalidate", %{v: 1}, 500)
  end

  test "same scopes survive rotation, keeping only read requires a new handshake", c do
    assert {:ok, _, s} = subscribe(c, c.socket)
    rotated = rotate(c.tokens, "api:write api:read")
    assert {:ok, _} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => c.signed})
    send(s.channel_pid, {:permissions_changed, c.id})
    assert_push("invalidate", %{v: 1}, 500)
    read = rotate(rotated, "api:read")
    send(s.channel_pid, :verify)
    assert_push("access_revoked", %{v: 1}, 500)
    assert :error = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => c.signed})
    assert {:ok, fresh} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => handshake(read)})
    assert {:ok, _, _} = subscribe(c, fresh)
  end

  test "live refresh sustains the socket until final expiry", c do
    Repo.query!("UPDATE oauth_tokens SET expires_at=0 WHERE value=$1", [c.tokens["access_token"]])
    assert mint(c.tokens).status == 401
    assert {:ok, _, s} = subscribe(c, c.socket)

    Repo.query!("UPDATE oauth_tokens SET api_refresh_deadline=0 WHERE value=$1", [
      c.tokens["access_token"]
    ])

    send(s.channel_pid, :verify)
    assert_push("access_revoked", %{v: 1}, 500)
  end

  test "removing the resource or the route closes subscriptions and stops delivery", c do
    assert {:ok, _, s} = subscribe(c, c.socket)
    Application.put_env(:goodbase_realtime, :resources, [])
    send(s.channel_pid, :verify)
    assert_push("access_revoked", %{v: 1}, 500)
    Application.put_env(:goodbase_realtime, :resources, resources())
    assert {:ok, _, s} = subscribe(c, c.socket)
    Application.put_env(:goodbase_web, :api_channels, %{})
    send(s.channel_pid, {:permissions_changed, c.id})
    assert_push("access_revoked", %{v: 1}, 500)
    refute_push("invalidate", _)
  end

  test "disabled OAuth closes subscriptions and refuses new ones", c do
    assert {:ok, _, s} = subscribe(c, c.socket)
    config = Keyword.put(Application.fetch_env!(:goodbase, Oauth), :enabled, false)
    TestEnv.put_env_on_exit(:goodbase, Oauth, config)
    send(s.channel_pid, :verify)
    assert_push("access_revoked", %{v: 1}, 500)
    assert {:error, %{reason: "not_found"}} = subscribe(c, c.socket)
  end

  test "a grant that cannot be checked closes the channel for retry", c do
    assert {:ok, _, s} = subscribe(c, c.socket)
    ref = Process.monitor(s.channel_pid)
    Repo.query!("ALTER TABLE oauth_api_grants RENAME TO grant_storage_offline")
    assert {:error, %{reason: "unavailable"}} = subscribe(c, c.socket)
    send(s.channel_pid, {:permissions_changed, c.id})
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 500
    refute_push("access_revoked", _)
    refute_push("invalidate", _)
  end

  describe "a resource with only a permission and an audience" do
    test "accepts a member with the permission and closes when the grant is revoked", c do
      account = GoodBase.Accounts.get_account(c.id)
      member = user_fixture()

      member
      |> account_user_fixture(account, nil)
      |> assign_role(role_fixture(account, %{permissions: ["members:view"]}))

      {{:ok, socket}, proof} = TestSocket.connect_oauth(member)
      assert {:ok, %{v: 1}, s} = subscribe(c, socket)
      send(s.channel_pid, {:permissions_changed, c.id})
      assert_push("invalidate", %{v: 1}, 500)

      :ok = Oauth.Grants.revoke_api(Scope.for_user(member), proof.client_id)
      send(s.channel_pid, {:permissions_changed, c.id})
      assert_push("access_revoked", %{v: 1}, 500)
      refute_push("invalidate", _)
      assert {:error, %{reason: "not_found"}} = subscribe(c, socket)
    end

    test "refuses a member without the permission", c do
      account = GoodBase.Accounts.get_account(c.id)
      member = user_fixture()

      member
      |> account_user_fixture(account, nil)
      |> assign_role(role_fixture(account, %{permissions: ["files:view"]}))

      {{:ok, socket}, _proof} = TestSocket.connect_oauth(member)
      assert {:error, %{reason: "not_found"}} = subscribe(c, socket)
    end

    test "refuses a grant without api:read", c do
      token = oauth_access_token_fixture(c.user, scopes: ["api:write"])
      assert mint(%{"access_token" => token}).status == 403
      assert {:error, _proof} = TestSocket.connect_oauth(c.user, ["api:write"])
    end
  end

  test "no feed accepts a service account, whatever it was granted", c do
    permissions = ["files:view", "files:upload", "files:delete", "files:manage"]

    TestEnv.put_env_on_exit(:goodbase, GoodBase.ServiceAccounts,
      external_permissions: permissions
    )

    feeds = for {p, i} <- Enum.with_index(permissions), do: {:"feed_#{i}", p}

    Application.put_env(
      :goodbase_realtime,
      :resources,
      for({name, p} <- feeds, do: {name, [permission: p, audience: :account]})
    )

    :ok = Realtime.validate!()
    account = GoodBase.Accounts.get_account(c.id)
    {credential, token} = service_account_credential_fixture(account, permissions: permissions)
    assert mint(%{"access_token" => token}).status == 403
    oauth = service_account_access_token_fixture(account, permissions: permissions)
    assert mint(%{"access_token" => oauth}).status == 403

    for payload <- [
          %{v: 2, auth: :api_key, proof: %{id: credential.id}},
          %{auth: :api_key, api_key_id: credential.id, account_id: c.id, scopes: ["api:read"]}
        ] do
      signed = ApiSocket.sign_token(payload)
      assert :error = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => signed})
    end

    {:ok, auth} = GoodBase.Credentials.authenticate_bearer(token, channel: :api)

    for {name, _permission} <- feeds do
      c = %{c | topic: "app:changes:#{account.slug}:#{name}"}
      # The owner may join, so only the principal is at fault below.
      assert {:ok, _, _} = subscribe(c, c.socket)

      for socket_auth <- [
            {:service_account, auth.scope.service_account.id},
            {:api_key, credential.id}
          ] do
        socket =
          c.socket
          |> Phoenix.Socket.assign(:socket_auth, socket_auth)
          |> Phoenix.Socket.assign(:current_scope, auth.scope)
          |> Phoenix.Socket.assign(:bound_account_id, c.id)

        assert {:error, %{reason: "not_found"}} = subscribe(c, socket)
      end
    end
  end

  test "expected account, exact shape, registration and live product policy are mandatory", c do
    for params <- [
          %{c.params | "account_id" => account_fixture().id},
          Map.put(c.params, "proof", %{})
        ] do
      assert {:error, %{reason: "not_found"}} = subscribe(%{c | params: params}, c.socket)
    end

    Application.put_env(:goodbase_realtime, :resources, [])
    assert {:error, %{reason: "not_found"}} = subscribe(c, c.socket)

    Application.put_env(
      :goodbase_realtime,
      :resources,
      resources(authorize: fn _ -> raise "down" end)
    )

    assert {:error, %{reason: "unavailable"}} = subscribe(c, c.socket)

    Application.put_env(
      :goodbase_realtime,
      :resources,
      resources(authorize: &(&1.account.id == c.id))
    )

    assert {:ok, _, s} = subscribe(c, c.socket)

    Application.put_env(
      :goodbase_realtime,
      :resources,
      resources(authorize: fn _ -> false end)
    )

    send(s.channel_pid, {:permissions_changed, c.id})
    assert_push("access_revoked", %{v: 1}, 500)
    refute_push("invalidate", _)
  end
end
