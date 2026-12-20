defmodule GoodBaseWeb.PluginResourceChannelTest do
  use GoodBaseWeb.ConnCase, async: false
  require Phoenix.ChannelTest
  import GoodBase.AuthorizationFixtures
  import GoodBase.AccountsFixtures, only: [oauth_access_token_fixture: 2]
  alias GoodBase.{Hooks, Plugins, TestEnv}
  alias GoodBase.Oauth.Grants
  alias GoodBaseWeb.{ApiSocket, AppChannel}

  @id "demo.channels"
  @app :resource_channel_fixture
  @namespace "resource_demo"

  def manifest do
    %{
      "format" => 1,
      "id" => @id,
      "version" => "1.0.0",
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  def handle(_, _, _, _), do: :ok

  def registrations do
    [
      %{
        kind: :channel,
        key: "feed",
        capability: "events",
        owns: true,
        options: %{module: __MODULE__, namespace: @namespace, policy: :scoped}
      }
    ]
  end

  def authorize(topic, _) do
    case Application.fetch_env!(:goodbase_web, __MODULE__)[topic] do
      nil -> :error
      id -> {:ok, id, "plugins:view"}
    end
  end

  def join(_, _, socket), do: {:ok, socket}
  def handle_in(_, _, socket), do: {:reply, :ok, socket}

  def handle_info(:refresh, socket) do
    Phoenix.Channel.push(socket, "changed", %{})
    {:noreply, socket}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  setup do
    old = Hooks.runtime()
    :ok = :application.load({:application, @app, [vsn: ~c"1.0.0", modules: [__MODULE__]]})

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Application.unload(@app)
    end)

    record = %{
      id: @id,
      app: @app,
      entry: __MODULE__,
      grants: [],
      activation: :installation,
      allowed_kinds: [:channel],
      registration_policies: %{{:channel, "feed", :scoped} => %{authorize: __MODULE__}}
    }

    TestEnv.put_env_on_exit(:goodbase, :extra_plugins, [])

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [record],
      registration_validators: [channel: AppChannel]
    )

    %{user: user, account: account} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    Hooks.validate!()
    assert {:ok, %{@id => :active}} = Plugins.Host.sync()
    on_exit(fn -> Plugins.Reconciler.repair() end)

    raw = oauth_access_token_fixture(user, scopes: ["api:read"])

    %{"data" => %{"token" => token}} =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> raw)
      |> post("/api/v1/socket_token")
      |> json_response(200)

    {:ok, socket} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => token})
    topic = "app:#{@namespace}:#{account.slug}:items"

    TestEnv.put_env_on_exit(:goodbase_web, __MODULE__, %{
      topic => account.id,
      (topic <> ":foreign") => Ecto.UUID.generate()
    })

    %{socket: socket, topic: topic, account: account, scope: scope}
  end

  test "resource owner is server-resolved and revocation stops queued deliveries", %{
    socket: socket,
    topic: topic,
    account: account
  } do
    assert {:error, _} =
             Phoenix.ChannelTest.join(socket, topic <> ":foreign", %{"account_id" => account.id})

    {:ok, _, joined} = Phoenix.ChannelTest.join(socket, topic)
    Process.unlink(joined.channel_pid)
    monitor = Process.monitor(joined.channel_pid)
    send(joined.channel_pid, :refresh)
    assert_receive %Phoenix.Socket.Message{event: "changed"}
    Application.put_env(:goodbase_web, __MODULE__, %{})
    send(joined.channel_pid, :refresh)
    assert_receive {:DOWN, ^monitor, :process, _, _}
    refute_received %Phoenix.Socket.Message{event: "changed"}
  end

  test "removed installation stops inbound messages", %{socket: socket, topic: topic} do
    {:ok, _, joined} = Phoenix.ChannelTest.join(socket, topic)
    Process.unlink(joined.channel_pid)
    monitor = Process.monitor(joined.channel_pid)
    Application.put_env(:goodbase, Plugins, [])
    Hooks.validate!()
    refute AppChannel.channel_module(@namespace)
    Phoenix.ChannelTest.push(joined, "test", %{})
    assert_receive {:DOWN, ^monitor, :process, _, _}
  end

  test "resource names cannot shadow host channels" do
    TestEnv.put_env_on_exit(:goodbase_web, :api_channels, %{@namespace => __MODULE__})
    assert_raise ArgumentError, ~r/conflicting.*channel/, fn -> Hooks.validate!() end
  end

  test "revoked credentials stop a private resource push", ctx do
    %{socket: socket, topic: topic} = ctx
    {:ok, _, joined} = Phoenix.ChannelTest.join(socket, topic)
    Process.unlink(joined.channel_pid)
    monitor = Process.monitor(joined.channel_pid)
    assert :ok = Grants.revoke_api(ctx.scope, socket.assigns.oauth_proof.client_id)
    send(joined.channel_pid, :refresh)
    assert_receive {:DOWN, ^monitor, :process, _, _}, 1000
    refute_received %Phoenix.Socket.Message{event: "changed"}
    assert {:error, _} = Phoenix.ChannelTest.join(socket, topic)
  end
end
