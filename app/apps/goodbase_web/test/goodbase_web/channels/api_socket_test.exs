defmodule GoodBaseWeb.ApiSocketTest do
  use GoodBaseWeb.ConnCase, async: false

  import Phoenix.ChannelTest, except: [connect: 2, connect: 3, push: 3]
  import GoodBase.AccountsFixtures
  import GoodBaseWeb.OauthFlow

  alias GoodBase.{Accounts, Notifications, Oauth}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Notifications.DeliverJob
  alias GoodBase.Oauth.{Grants, Provisioning}
  alias GoodBaseWeb.{ApiCors, ApiSocket, AppChannel, NotificationsChannel}

  @endpoint GoodBaseWeb.Endpoint

  defmodule FakeDownstreamChannel do
    use Phoenix.Channel

    @impl true
    def join("app:widgets:" <> id, _params, socket) do
      {:ok, %{widget_id: id}, Phoenix.Socket.assign(socket, :widget_id, id)}
    end

    @impl true
    def handle_in("ping", %{"n" => n}, socket) do
      {:reply, {:ok, %{pong: n, widget_id: socket.assigns.widget_id}}, socket}
    end
  end

  setup do
    :ok = Provisioning.provision()
    :ok
  end

  defp user_with_account_fixture do
    user = user_fixture()
    account = account_fixture()
    _au = account_user_fixture(user, account, :owner)
    {user, account}
  end

  describe "POST /api/v1/socket_token" do
    @tag :oauth
    test "mints a 60s token for OAuth callers, rejects service accounts and admin keys" do
      {user, account} = user_with_account_fixture()
      oauth_token = api_access_token(user, scope: "api:read")

      oauth_resp =
        build_conn()
        |> put_req_header("authorization", "Bearer #{oauth_token}")
        |> post("/api/v1/socket_token")
        |> json_response(200)

      assert is_binary(oauth_resp["data"]["token"])
      assert oauth_resp["data"]["expires_in"] == 60

      {_admin_key, admin_key} = admin_api_key_fixture()

      for key <- [
            service_account_api_key_fixture(account),
            service_account_access_token_fixture(account),
            admin_key
          ] do
        assert build_conn()
               |> put_req_header("authorization", "Bearer #{key}")
               |> post("/api/v1/socket_token")
               |> json_response(403)
      end
    end
  end

  describe "ApiCors.check_origin?/1" do
    test "allows configured cors_origins and endpoint origin, rejects others" do
      prev = Application.get_env(:goodbase_web, :cors_origins, [])

      Application.put_env(:goodbase_web, :cors_origins, [
        "http://localhost:3000",
        "https://app.example.com"
      ])

      on_exit(fn -> Application.put_env(:goodbase_web, :cors_origins, prev) end)

      assert ApiCors.check_origin?(URI.parse("http://localhost:3000"))
      assert ApiCors.check_origin?(URI.parse("https://app.example.com"))
      assert ApiCors.check_origin?(URI.parse("https://app.example.com:443"))
      assert ApiCors.check_origin?(URI.parse(GoodBaseWeb.Endpoint.url()))
      refute ApiCors.check_origin?(URI.parse("https://evil.example.com"))
      refute ApiCors.check_origin?(URI.parse("http://localhost:9999"))
    end
  end

  describe "ApiSocket connect/3" do
    @tag :oauth
    test "connects with valid OAuth socket token and rejects after grant revocation" do
      {user, _account} = user_with_account_fixture()
      oauth_token = api_access_token(user, scope: "api:read")

      %{"data" => %{"token" => socket_token}} =
        build_conn()
        |> put_req_header("authorization", "Bearer #{oauth_token}")
        |> post("/api/v1/socket_token")
        |> json_response(200)

      assert {:ok, socket} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => socket_token})
      proof = socket.assigns.oauth_proof
      assert ApiSocket.id(socket) == "api_socket:oauth:#{proof.grant_id}:1"

      :ok = Grants.revoke_api(Scope.for_user(user), Oauth.spa_client_id())

      assert :error = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => socket_token})
    end

    @tag :oauth
    test "rejects OAuth socket token after POST /oauth/revoke" do
      {user, _account} = user_with_account_fixture()
      oauth_token = api_access_token(user, scope: "api:read")

      %{"data" => %{"token" => socket_token}} =
        build_conn()
        |> put_req_header("authorization", "Bearer #{oauth_token}")
        |> post("/api/v1/socket_token")
        |> json_response(200)

      revoke_conn =
        build_conn()
        |> post("/oauth/revoke", %{
          "token" => oauth_token,
          "client_id" => Oauth.spa_client_id()
        })

      assert revoke_conn.status == 200
      assert :error = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => socket_token})
    end

    @tag :oauth
    test "rejects unconfirmed user socket token" do
      {user, _account} = user_with_account_fixture()
      oauth_token = api_access_token(user, scope: "api:read")

      %{"data" => %{"token" => socket_token}} =
        build_conn()
        |> put_req_header("authorization", "Bearer #{oauth_token}")
        |> post("/api/v1/socket_token")
        |> json_response(200)

      user
      |> Ecto.Changeset.change(confirmed_at: nil)
      |> GoodBase.Repo.update!()

      assert :error = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => socket_token})
    end

    test "rejects missing or invalid tokens" do
      assert :error = Phoenix.ChannelTest.connect(ApiSocket, %{})
      assert :error = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => "not-a-valid-token"})
    end
  end

  describe "NotificationsChannel" do
    @tag :oauth
    test "joins notifications:<slug>, pushes live notifications and mark_read events" do
      {user, account} = user_with_account_fixture()
      other_account = account_fixture()
      oauth_token = api_access_token(user, scope: "api:read")

      %{"data" => %{"token" => socket_token}} =
        build_conn()
        |> put_req_header("authorization", "Bearer #{oauth_token}")
        |> post("/api/v1/socket_token")
        |> json_response(200)

      {:ok, socket} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => socket_token})

      assert {:error, %{reason: "not_found"}} =
               subscribe_and_join(
                 socket,
                 NotificationsChannel,
                 "notifications:#{other_account.slug}"
               )

      assert {:ok, %{unread_count: 0}, channel_socket} =
               subscribe_and_join(socket, NotificationsChannel, "notifications:#{account.slug}")

      {:ok, 1} =
        Notifications.notify(account.id, "members:added", [user.id],
          params: %{"account_name" => account.name}
        )

      {:ok, [%{notification: notif}]} =
        Notifications.list_notifications(channel_socket.assigns.account_scope)

      DeliverJob.run(%{"ids" => [notif.id]})

      notif_id = notif.id
      assert_push "notification", %{id: ^notif_id, unread_count: 1}

      {:ok, 1} = Notifications.mark_read(channel_socket.assigns.account_scope, %{all: true})
      assert_push "notifications_marked", %{selection: %{all: true}, unread_count: 0}
    end

    @tag :oauth
    test "disconnects when member is locked, removed, or account is suspended" do
      {owner, account} = user_with_account_fixture()
      member = user_fixture()
      member_au = account_user_fixture(member, account, :member)

      oauth_token = api_access_token(member, scope: "api:read")

      %{"data" => %{"token" => socket_token}} =
        build_conn()
        |> put_req_header("authorization", "Bearer #{oauth_token}")
        |> post("/api/v1/socket_token")
        |> json_response(200)

      {:ok, socket} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => socket_token})

      {:ok, _, channel_socket} =
        subscribe_and_join(socket, NotificationsChannel, "notifications:#{account.slug}")

      ref = Process.monitor(channel_socket.channel_pid)

      member_au
      |> Ecto.Changeset.change(locked_at: DateTime.utc_now())
      |> GoodBase.Repo.update!()

      GoodBase.Authorization.broadcast_permissions_changed(account.id)
      assert_receive {:DOWN, ^ref, :process, _, :normal}

      owner_token = api_access_token(owner, scope: "api:read")

      %{"data" => %{"token" => owner_socket_token}} =
        build_conn()
        |> put_req_header("authorization", "Bearer #{owner_token}")
        |> post("/api/v1/socket_token")
        |> json_response(200)

      {:ok, owner_socket} =
        Phoenix.ChannelTest.connect(ApiSocket, %{"token" => owner_socket_token})

      {:ok, _, owner_channel} =
        subscribe_and_join(owner_socket, NotificationsChannel, "notifications:#{account.slug}")

      owner_ref = Process.monitor(owner_channel.channel_pid)
      {:ok, _} = Accounts.set_account_status(account, :suspended)
      assert_receive {:DOWN, ^owner_ref, :process, _, :normal}
    end
  end

  describe "authorize_account/3" do
    test "returns the live scope, and tells a lost scope from a lost permission or an outage" do
      {_owner, account} = user_with_account_fixture()
      member = user_fixture()
      account_user_fixture(member, account, :member)
      %{token: token, client: client} = oauth_access_fixture(member, scopes: ["api:read"])

      %{"data" => %{"token" => socket_token}} =
        build_conn()
        |> put_req_header("authorization", "Bearer #{token}")
        |> post("/api/v1/socket_token")
        |> json_response(200)

      {:ok, socket} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => socket_token})

      assert {:ok, %Scope{account: %{id: id}}} =
               ApiSocket.authorize_account(socket, account.id, "members:view")

      assert id == account.id

      assert {:error, :not_found} =
               ApiSocket.authorize_account(socket, account.id, "members:invite")

      assert {:error, :not_found} = ApiSocket.authorize_account(socket, account_fixture().id, nil)

      write_only = oauth_access_token_fixture(member, scopes: ["api:write"], client: client)

      {:ok, %{oauth_info: %{proof: proof}}} =
        GoodBase.Credentials.authenticate_bearer(write_only,
          channel: :api,
          resource: Oauth.api_url()
        )

      assert {:error, :insufficient_scope} =
               socket
               |> Phoenix.Socket.assign(:oauth_proof, proof)
               |> ApiSocket.authorize_account(account.id, nil)

      # Every query on this connection now fails, until the test rolls back.
      GoodBase.Repo.query!("SET LOCAL search_path TO pg_temp")
      assert {:error, :unavailable} = ApiSocket.authorize_account(socket, account.id, nil)
    end
  end

  describe "AppChannel downstream dispatcher" do
    @tag :oauth
    test "dispatches app:<name>:<subtopic> to configured :api_channels module" do
      prev = Application.get_env(:goodbase_web, :api_channels, %{})
      Application.put_env(:goodbase_web, :api_channels, %{"widgets" => FakeDownstreamChannel})
      on_exit(fn -> Application.put_env(:goodbase_web, :api_channels, prev) end)

      {user, _account} = user_with_account_fixture()
      oauth_token = api_access_token(user, scope: "api:read")

      %{"data" => %{"token" => socket_token}} =
        build_conn()
        |> put_req_header("authorization", "Bearer #{oauth_token}")
        |> post("/api/v1/socket_token")
        |> json_response(200)

      {:ok, socket} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => socket_token})

      assert {:error, %{reason: "not_found"}} =
               subscribe_and_join(socket, AppChannel, "app:unknown:123")

      assert {:ok, %{widget_id: "w-42"}, channel_socket} =
               subscribe_and_join(socket, AppChannel, "app:widgets:w-42")

      ref = Phoenix.ChannelTest.push(channel_socket, "ping", %{"n" => 7})
      assert_reply ref, :ok, %{pong: 7, widget_id: "w-42"}
    end
  end
end
