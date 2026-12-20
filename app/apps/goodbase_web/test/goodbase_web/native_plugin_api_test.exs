defmodule GoodBaseWeb.NativePluginApiTest do
  use GoodBaseWeb.ConnCase, async: false
  import GoodBase.AuthorizationFixtures

  import GoodBase.AccountsFixtures,
    only: [oauth_access_token_fixture: 2, service_account_api_key_fixture: 1]

  import Phoenix.ChannelTest, except: [connect: 2, connect: 3, push: 3]
  alias GoodBase.{Authorization, Hooks, Plugins, Repo, TestEnv}
  alias GoodBase.Oauth.{Grants, Provisioning}
  alias GoodBase.Plugins.Administration
  alias GoodBaseWeb.{ApiRouter, ApiSocket, ApiSpec, AppChannel}
  alias OpenApiSpex.Plug.Cache

  @id "acme.native"
  @path "/api/v1/native"
  defmodule Controller do
    use GoodBaseWeb, :controller
    use OpenApiSpex.ControllerSpecs
    use GoodBaseWeb.ApiAccess
    access(:show, scope: :read, permission: "plugins:view")
    access(:create, scope: :write, permission: "plugins:manage")
    plug :before_write when action == :create

    defp before_write(conn, _) do
      if fun = Process.get(:before_write), do: fun.()
      conn
    end

    @response {"Account", "application/json",
               %OpenApiSpex.Schema{
                 type: :object,
                 required: [:account_id],
                 properties: %{account_id: %OpenApiSpex.Schema{type: :string}}
               }}
    operation(:show,
      operation_id: "nativeAccount",
      summary: "Read native account",
      "x-goodbase": %{kind: "query", resource: "native_account", cache: %{persist: false}},
      responses: [ok: @response]
    )

    operation(:create,
      operation_id: "nativeUpdate",
      summary: "Update native account",
      "x-goodbase": %{kind: "mutation", invalidates: ["native_account"]},
      responses: [ok: @response]
    )

    def show(conn, _), do: json(conn, %{account_id: conn.assigns.current_scope.account.id})

    def create(conn, params) do
      send(self(), {:write, Repo.managed_transaction?()})
      account = conn.assigns.current_scope.account
      account |> Ecto.Changeset.change(name: "Native update") |> Repo.update!()

      conn =
        cond do
          params["retry_once"] && Process.get(:retry_once_remaining, 0) > 0 ->
            Process.put(:retry_once_remaining, Process.get(:retry_once_remaining) - 1)
            conn |> GoodBaseWeb.ApiAccess.retry_write() |> send_resp(422, "")

          params["fail"] ->
            send_resp(conn, 409, "")

          true ->
            show(conn, params)
        end

      if params["check_buffered"] do
        send(self(), {:sent_during_tx, match?({:plug_conn, :sent}, receive_sent())})
      end

      conn
    end

    defp receive_sent do
      receive do
        {:plug_conn, :sent} = msg -> msg
      after
        0 -> nil
      end
    end
  end

  defmodule Router do
    use GoodBaseWeb.ApiRouter
    import Phoenix.ConnTest, only: []

    scope "/api/v1/native" do
      pipe_through :api_authenticated
      get "/", Controller, :show
      post "/", Controller, :create
    end
  end

  defmodule Host do
    use GoodBaseWeb.ApiRouter
    import Phoenix.ConnTest, only: []
    get "/api/v1/native/:id", Controller, :show
  end

  defmodule Dynamic do
    use GoodBaseWeb.ApiRouter
    import Phoenix.ConnTest, only: []
    get "/api/v1/native/:slug", Controller, :create
  end

  defmodule Channel do
    use Phoenix.Channel
    intercept ["filtered"]
    def permission, do: "plugins:view"
    def outbound_events, do: ~w(filtered direct)
    @impl true
    def join(_, %{"miss" => true}, socket) do
      :ok = Phoenix.PubSub.unsubscribe(GoodBase.PubSub, "goodbase:plugins")
      {:ok, socket}
    end

    def join(_, _, socket), do: {:ok, socket}
    @impl true
    def handle_out("filtered", _, socket) do
      Phoenix.Channel.push(socket, "filtered", %{filtered: true})
      {:noreply, socket}
    end

    @impl true
    def handle_in("ping", _, socket), do: {:reply, {:ok, %{}}, socket}
  end

  def manifest,
    do: %{
      "format" => 1,
      "id" => @id,
      "version" => "1.0.0",
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }

  def handle(_, _, _, _), do: :ok
  def services, do: []
  def call(_, _, _, _), do: :ok

  def extensions,
    do: %{
      surfaces: [
        %{
          "id" => "read",
          "permission" => "read",
          "kind" => "read",
          "description" => "Native account",
          "version" => 1,
          "input" => %{},
          "output" => %{},
          "channels" => ~w(api page),
          "page" => %{"key" => "overview", "label" => "Overview", "order" => 1, "actions" => []}
        }
      ]
    }

  def surface_operations, do: ["read"]
  def surface("read", _, _, _), do: {:ok, %{}}

  def registrations do
    [
      %{
        kind: :api_router,
        key: "api",
        capability: "read",
        options: %{module: Process.get(:router, Router), prefix: @path}
      },
      %{
        kind: :channel,
        key: "events",
        capability: "read",
        options: %{module: Channel, namespace: "native"}
      }
    ]
  end

  setup do
    old = Hooks.runtime()
    Cache.adapter().erase(ApiSpec)
    on_exit(fn -> Cache.adapter().erase(ApiSpec) end)

    :ok =
      :application.load(
        {:application, :native_api_fixture,
         [vsn: ~c"1.0.0", modules: [__MODULE__, Router, Dynamic, Channel, Controller]]}
      )

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Application.unload(:native_api_fixture)
    end)

    record = %{
      id: @id,
      app: :native_api_fixture,
      entry: __MODULE__,
      adapter: __MODULE__,
      grants: [],
      activation: :account,
      allowed_kinds: [:api_router, :channel]
    }

    TestEnv.put_env_on_exit(:goodbase, :extra_plugins, [])

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [record],
      registration_validators: [api_router: ApiRouter, channel: AppChannel]
    )

    on_exit(fn -> Plugins.Reconciler.repair() end)
    %{user: user, account: account} = member_with_template_role("owner")
    %{scope: account_scope_fixture(user, account)}
  end

  defp attrs,
    do: %{
      contract_id: Plugins.catalog().activation[@id].contract_id,
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: ["read"]
    }

  defp enable(scope), do: assert({:ok, _} = Administration.enable(scope, @id, attrs(), 0))

  defp member(scope, scopes \\ ~w(api:read api:write)) do
    scope.user
    |> oauth_access_token_fixture(scopes: scopes)
    |> bearer()
    |> put_req_header("x-goodbase-account", scope.account.slug)
  end

  defp bearer(raw), do: put_req_header(build_conn(), "authorization", "Bearer " <> raw)

  test "account OpenAPI follows native activation", %{scope: scope} do
    Hooks.validate!()
    conn = member(scope)

    paths = fn ->
      get(conn, "/api/v1/account/openapi") |> json_response(200) |> Map.fetch!("paths")
    end

    refute paths.()[@path]
    enable(scope)
    assert paths.()[@path]["get"]["operationId"] == "nativeAccount"
    assert {:ok, _} = Administration.disable(scope, @id, 1)
    refute paths.()[@path]
  end

  test "installed app operations and active page disappear on exclusion", %{scope: scope} do
    Hooks.validate!()
    assert Router in ApiRouter.routers()
    assert ApiSpec.spec({:plugin, @id}).paths[@path].get.operationId == "nativeAccount"
    assert ApiSpec.spec().paths[@path].get.extensions["x-goodbase"].resource == "native_account"
    refute ApiSpec.spec(:upstream).paths[@path]
    refute ApiSpec.spec(:app).paths[@path]
    conn = member(scope)
    assert %{"data" => []} = get(conn, "/api/v1/plugins") |> json_response(200)
    enable(scope)

    assert %{"data" => [%{"id" => @id, "pages" => [%{"key" => "overview", "read" => "read"}]}]} =
             get(conn, "/api/v1/plugins") |> json_response(200)

    snapshot("included", conn)
    Application.put_env(:goodbase, Plugins, [])
    Hooks.validate!()
    snapshot("excluded", conn)
    refute ApiSpec.spec().paths[@path]
    assert %{"data" => []} = get(conn, "/api/v1/plugins") |> json_response(200)
  end

  defp snapshot(kind, conn) do
    spec =
      ApiSpec.spec({:plugin, @id})
      |> OpenApiSpex.OpenApi.to_map(vendor_extensions: false)
      |> Jason.encode!()
      |> Jason.decode!()

    doc = %{
      "openapi" => spec["openapi"],
      "paths" => Map.take(spec["paths"], [@path]),
      "info" => %{"title" => "Native fixture", "version" => "1.0.0"},
      "components" => Map.take(spec["components"], ["securitySchemes"]),
      "security" => spec["security"]
    }

    pages =
      get(conn, "/api/v1/plugins")
      |> json_response(200)
      |> update_in(["data", Access.all(), "generation"], fn _ -> "fixture-generation" end)

    for {suffix, value} <- [{"openapi", doc}, {"pages", pages}] do
      path = Path.expand("../fixtures/native_plugin/#{kind}-#{suffix}.json", __DIR__)
      assert value == Jason.decode!(File.read!(path))
    end
  end

  test "collisions reject either spelling, operation reuse and channel shadowing" do
    TestEnv.put_env_on_exit(:goodbase_web, :api_router, Host)
    Process.put(:router, Dynamic)

    assert_raise ArgumentError, ~r/conflicting.*route.*host.*acme.native/, fn ->
      Hooks.validate!()
    end

    Process.delete(:router)

    assert_raise ArgumentError, ~r/conflicting.*operation.*host.*acme.native/, fn ->
      Hooks.validate!()
    end

    Application.put_env(:goodbase_web, :api_router, Router)

    assert_raise ArgumentError, ~r/conflicting.*route.*host.*acme.native/, fn ->
      Hooks.validate!()
    end

    Application.put_env(:goodbase_web, :api_router, nil)
    TestEnv.put_env_on_exit(:goodbase_web, :api_channels, %{"native" => Channel})

    assert_raise ArgumentError, ~r/conflicting.*channel.*host.*acme.native/, fn ->
      Hooks.validate!()
    end
  end

  test "installation writes commit only on success and retain domain errors", %{scope: scope} do
    opts = Application.fetch_env!(:goodbase, Plugins)

    Application.put_env(
      :goodbase,
      Plugins,
      update_in(opts, [:admitted, Access.all()], &Map.put(&1, :activation, :installation))
    )

    Hooks.validate!()
    {:ok, _} = Plugins.Host.sync()
    conn = member(scope)
    assert get(conn, @path).status == 200
    assert post(conn, @path, %{"fail" => true}).status == 409
    assert Repo.reload!(scope.account).name == scope.account.name
    assert post(conn, @path).status == 200
    assert Repo.reload!(scope.account).name == "Native update"

    assert {:ok, %{current: 3}} =
             GoodBase.Usage.status(scope.account.id, "usage.api", DateTime.utc_now())
  end

  test "plugin writes buffer HTTP send until commit and retry once on retry_write", %{
    scope: scope
  } do
    Hooks.validate!()
    enable(scope)
    conn = member(scope)
    assert post(conn, @path, %{"check_buffered" => true}).status == 200
    assert_received {:sent_during_tx, false}
    assert_received {:plug_conn, :sent}

    Process.put(:retry_once_remaining, 1)
    assert post(conn, @path, %{"retry_once" => true}).status == 200
    assert_received {:write, true}
    assert_received {:write, true}
    assert Repo.reload!(scope.account).name == "Native update"

    assert {:ok, %{current: 2}} =
             GoodBase.Usage.status(scope.account.id, "usage.api", DateTime.utc_now())
  end

  defmodule BadAccessController do
    use GoodBaseWeb, :controller
    use GoodBaseWeb.ApiAccess
    access(:pub, public: true)
    access(:admin, scope: :read, permission: nil, superadmin: true)
    access(:user_only, scope: :read, permission: nil, user_scoped: true)
    access(:cross, scope: :read, permission: "plugins:view", cross_account: true)
    access(:no_perm, scope: :read, permission: nil)
    access(:read_only, scope: :read, permission: "plugins:view")
    access(:write_only, scope: :write, permission: "plugins:manage")

    def pub(conn, _), do: send_resp(conn, 200, "")
    def admin(conn, _), do: send_resp(conn, 200, "")
    def user_only(conn, _), do: send_resp(conn, 200, "")
    def cross(conn, _), do: send_resp(conn, 200, "")
    def no_perm(conn, _), do: send_resp(conn, 200, "")
    def read_only(conn, _), do: send_resp(conn, 200, "")
    def write_only(conn, _), do: send_resp(conn, 200, "")
  end

  defmodule PublicRouter do
    use GoodBaseWeb.ApiRouter
    import Phoenix.ConnTest, only: []

    scope "/api/v1/bad-native" do
      pipe_through :api_authenticated
      get "/check", BadAccessController, :pub
    end
  end

  defmodule AdminRouter do
    use GoodBaseWeb.ApiRouter
    import Phoenix.ConnTest, only: []

    scope "/api/v1/bad-native" do
      pipe_through :api_authenticated
      get "/check", BadAccessController, :admin
    end
  end

  defmodule UserScopedRouter do
    use GoodBaseWeb.ApiRouter
    import Phoenix.ConnTest, only: []

    scope "/api/v1/bad-native" do
      pipe_through :api_authenticated
      get "/check", BadAccessController, :user_only
    end
  end

  defmodule CrossAccountRouter do
    use GoodBaseWeb.ApiRouter
    import Phoenix.ConnTest, only: []

    scope "/api/v1/bad-native" do
      pipe_through :api_authenticated
      get "/check", BadAccessController, :cross
    end
  end

  defmodule NilPermRouter do
    use GoodBaseWeb.ApiRouter
    import Phoenix.ConnTest, only: []

    scope "/api/v1/bad-native" do
      pipe_through :api_authenticated
      get "/check", BadAccessController, :no_perm
    end
  end

  defmodule PostReadRouter do
    use GoodBaseWeb.ApiRouter
    import Phoenix.ConnTest, only: []

    scope "/api/v1/bad-native" do
      pipe_through :api_authenticated
      post "/check", BadAccessController, :read_only
    end
  end

  defmodule GetWriteRouter do
    use GoodBaseWeb.ApiRouter
    import Phoenix.ConnTest, only: []

    scope "/api/v1/bad-native" do
      pipe_through :api_authenticated
      get "/check", BadAccessController, :write_only
    end
  end

  test "native api_router rejects public, superadmin, user_scoped, cross_account, nil permission and mismatched verb scopes" do
    for router <- [
          PublicRouter,
          AdminRouter,
          UserScopedRouter,
          CrossAccountRouter,
          NilPermRouter,
          PostReadRouter,
          GetWriteRouter
        ] do
      reg = %GoodBase.Plugins.Registration{
        plugin_id: @id,
        kind: :api_router,
        key: "bad",
        capability: "read",
        options: %{module: router, prefix: "/api/v1/bad-native"}
      }

      catalog = %GoodBase.Plugins.Catalog{
        order: [@id],
        by_id: %{@id => %{registrations: [reg]}}
      }

      assert_raise ArgumentError, ~r/requires account permission and matching scope/, fn ->
        ApiRouter.validate_catalog!(catalog)
      end
    end
  end

  test "host routers keep their configured precedence while a plugin is installed", %{
    scope: scope
  } do
    TestEnv.put_env_on_exit(:goodbase_web, :api_router, UserAppWeb.ApiRouter)
    TestEnv.put_env_on_exit(:goodbase_web, :extra_api_routers, default: Router)
    Hooks.validate!()
    assert hd(ApiRouter.routers()) == UserAppWeb.ApiRouter
    assert get(member(scope), "/api/v1/widgets").status == 200
    assert get(member(scope), @path).status == 403
  end

  test "account and credential checks precede a transaction that rejects replaced activations", %{
    scope: scope
  } do
    Hooks.validate!()
    conn = member(scope)
    assert get(build_conn(), @path).status == 401
    assert get(conn, @path).status == 403
    assert post(conn, @path).status == 403
    enable(scope)
    assert get(conn, @path) |> json_response(200) == %{"account_id" => scope.account.id}
    assert post(member(scope, ["api:read"]), @path).status == 403
    assert get(put_req_header(conn, "x-goodbase-account", "other"), @path).status == 404
    assert get(put_req_header(conn, "x-goodbase-account", "not a slug"), @path).status == 400

    machine = scope.account |> service_account_api_key_fixture() |> bearer()
    assert get(machine, @path).status == 403
    assert post(machine, @path).status == 403
    refute_received {:write, _}

    Process.put(:before_write, fn -> GoodBase.PluginAccessFixtures.cycle!(scope, @id, attrs()) end)

    assert post(conn, @path).status == 403
    refute_received {:write, _}
    assert Repo.reload!(scope.account).name == scope.account.name
    Process.delete(:before_write)
    assert post(conn, @path).status == 200
    assert_received {:write, true}

    assert {:ok, _} =
             Authorization.set_account_permissions(scope.account, :custom, ["members:view"])

    assert get(conn, @path).status == 403
    assert post(conn, @path).status == 403
    refute_received {:write, _}
  end

  @tag :oauth
  test "OAuth resolves the selected account before checking activation", %{scope: scope} do
    :ok = Provisioning.provision()
    Hooks.validate!()
    enable(scope)
    other = GoodBase.AccountsFixtures.account_fixture()
    GoodBase.AccountsFixtures.account_user_fixture(scope.user, other, :owner)
    raw = GoodBaseWeb.OauthFlow.api_access_token(scope.user)
    conn = put_req_header(build_conn(), "authorization", "Bearer " <> raw)
    active = put_req_header(conn, "x-goodbase-account", scope.account.slug)
    inactive = put_req_header(conn, "x-goodbase-account", other.slug)
    assert get(active, @path) |> json_response(200) == %{"account_id" => scope.account.id}
    assert get(inactive, @path).status == 403
    assert post(inactive, @path).status == 403
    assert Repo.reload!(other).name == other.name
  end

  defp socket_for(scope) do
    %{"data" => %{"token" => token}} =
      scope.user
      |> oauth_access_token_fixture(scopes: ["api:read"])
      |> bearer()
      |> post("/api/v1/socket_token")
      |> json_response(200)

    {:ok, socket} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => token})
    socket
  end

  defp monitor_channel(socket) do
    Process.unlink(socket.channel_pid)
    Process.monitor(socket.channel_pid)
  end

  test "private delivery covers both event classes and drops queued data after a cycle", %{
    scope: scope
  } do
    Hooks.validate!()
    socket = socket_for(scope)
    topic = "app:native:" <> scope.account.id
    assert {:error, _} = join(socket, topic)
    enable(scope)
    assert {:error, _} = join(socket, "app:native:" <> Ecto.UUID.generate())
    {:ok, _, joined} = subscribe_and_join(socket, topic)
    monitor = monitor_channel(joined)
    ref = Phoenix.ChannelTest.push(joined, "ping", %{})
    assert_reply ref, :ok
    assert {:error, _} = AppChannel.publish(topic, "unknown", %{})
    assert :ok = AppChannel.publish(topic, "filtered", %{secret: true})
    assert_push "filtered", %{filtered: true}
    assert :ok = AppChannel.publish(topic, "direct", %{value: 1})
    assert_push "direct", %{value: 1}
    refute_broadcast "direct", _
    refute_broadcast "filtered", _
    :sys.suspend(joined.channel_pid)
    :ok = AppChannel.publish(topic, "direct", %{value: 2})
    GoodBase.PluginAccessFixtures.cycle!(scope, @id, attrs())
    :sys.resume(joined.channel_pid)
    assert_receive {:DOWN, ^monitor, _, _, _}, 1000
    refute_push "direct", %{value: 2}
    assert {:ok, _, _} = join(socket, topic)
  end

  for direction <- [:inbound, :outbound] do
    @direction direction
    test "missed disable notification stops #{@direction} delivery", %{scope: scope} do
      Hooks.validate!()
      enable(scope)
      socket = socket_for(scope)
      topic = "app:native:" <> scope.account.id
      {:ok, _, joined} = join(socket, topic, %{"miss" => true})
      monitor = monitor_channel(joined)
      assert {:ok, _} = Administration.disable(scope, @id, 1)
      assert Process.alive?(joined.channel_pid)

      ref =
        case @direction do
          :inbound -> Phoenix.ChannelTest.push(joined, "ping", %{})
          :outbound -> AppChannel.publish(topic, "filtered", %{secret: true})
        end

      assert_receive {:DOWN, ^monitor, _, _, _}, 1000
      refute_push "filtered", _
      refute_reply ref, :ok
    end
  end

  test "a revoked socket credential stops the next private push", %{scope: scope} do
    Hooks.validate!()
    enable(scope)
    socket = socket_for(scope)
    topic = "app:native:" <> scope.account.id
    {:ok, _, joined} = join(socket, topic)
    monitor = monitor_channel(joined)
    assert :ok = Grants.revoke_api(scope, socket.assigns.oauth_proof.client_id)
    :ok = AppChannel.publish(topic, "direct", %{secret: true})
    assert_receive {:DOWN, ^monitor, _, _, _}, 1000
    refute_push "direct", _
    assert {:error, _} = join(socket, topic)
  end

  test "disable closes open channels and denies new joins", %{scope: scope} do
    Hooks.validate!()
    enable(scope)
    socket = socket_for(scope)
    topic = "app:native:" <> scope.account.id
    {:ok, _, joined} = join(socket, topic)
    monitor = monitor_channel(joined)
    assert {:ok, _} = Administration.disable(scope, @id, 1)
    assert_receive {:DOWN, ^monitor, _, _, _}, 1000
    assert {:error, _} = join(socket, topic)
  end

  defmodule BadPermChannel do
    use Phoenix.Channel
    def permission, do: "unknown:permission"
    def outbound_events, do: ~w(direct)
    @impl true
    def join(_, _, socket), do: {:ok, socket}
  end

  defmodule BadEventsChannel do
    use Phoenix.Channel
    def permission, do: "plugins:view"
    def outbound_events, do: [123]
    @impl true
    def join(_, _, socket), do: {:ok, socket}
  end

  test "permission revocation exits open channels, public topic broadcasts are dropped and invalid channel declarations fail admission",
       %{scope: scope} do
    Hooks.validate!()
    enable(scope)
    socket = socket_for(scope)
    topic = "app:native:" <> scope.account.id
    {:ok, _, joined} = join(socket, topic)
    monitor = monitor_channel(joined)

    # Public-topic broadcast must be dropped by AppChannel.handle_out/3
    :ok =
      Phoenix.PubSub.broadcast(GoodBase.PubSub, topic, %Phoenix.Socket.Broadcast{
        topic: topic,
        event: "direct",
        payload: %{leaked: true}
      })

    refute_push "direct", %{leaked: true}

    # Live permission revocation must terminate the joined channel
    assert {:ok, _} = Authorization.set_account_permissions(scope.account, :custom, [])
    assert_receive {:DOWN, ^monitor, _, _, _}, 1000
    refute_push "direct", _

    bad_perm_reg = %GoodBase.Plugins.Registration{
      plugin_id: @id,
      kind: :channel,
      key: "bad_perm",
      capability: "read",
      options: %{module: BadPermChannel, namespace: "badnative"}
    }

    bad_perm_catalog = %GoodBase.Plugins.Catalog{
      order: [@id],
      by_id: %{@id => %{registrations: [bad_perm_reg]}}
    }

    assert_raise ArgumentError, fn -> AppChannel.validate_catalog!(bad_perm_catalog) end

    bad_events_reg = %GoodBase.Plugins.Registration{
      plugin_id: @id,
      kind: :channel,
      key: "bad_events",
      capability: "read",
      options: %{module: BadEventsChannel, namespace: "badnative"}
    }

    assert_raise ArgumentError, fn -> AppChannel.validate!(bad_events_reg) end
  end
end
