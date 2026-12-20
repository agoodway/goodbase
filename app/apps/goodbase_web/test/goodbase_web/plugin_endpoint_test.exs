defmodule GoodBaseWeb.PluginEndpointTest do
  use GoodBase.DataCase, async: false
  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest, only: [render_component: 2]
  import Plug.Test
  alias GoodBase.Plugins
  alias GoodBase.Plugins.{Cache, Installation, Registration}
  alias GoodBase.TestEnv
  alias GoodBaseWeb.{AppChannel, PluginEndpoint}
  alias GoodBaseWeb.Plugs.{BrowserPlugs, EndpointPlugs}
  alias Mix.Tasks.Goodbase.Plugins.Assets
  alias Phoenix.Component.MacroComponent
  alias Phoenix.Socket.Transport

  setup do
    Repo.insert!(%Installation{
      plugin_id: "demo",
      mode: :installation,
      enabled: true,
      status: :active,
      generation: Ecto.UUID.generate(),
      revision: 1,
      contract_id: "one",
      settings_version: 1
    })

    Cache.evict_installation("demo")
    on_exit(fn -> Cache.evict_installation("demo") end)

    :ok
  end

  defp row(kind, options) do
    %Registration{
      plugin_id: "demo",
      key: "demo",
      kind: kind,
      capability: nil,
      options: Map.put(options, :module, __MODULE__)
    }
  end

  defp catalog(rows, extra \\ %{}),
    do: %{
      order: ["demo"],
      by_id: %{
        "demo" =>
          Map.merge(
            %{app: :demo, activation: :installation, registrations: rows, contract_id: "one"},
            extra
          )
      }
    }

  def init(opts), do: opts

  def call(conn, _) do
    if conn.private[:plug_session] do
      send(self(), {:session, Plug.Conn.get_session(conn, :user)})
      conn
    else
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(self(), {:raw, body})
      Plug.Conn.halt(conn)
    end
  end

  def on_mount(:default, _, session, socket) do
    send(self(), {:mount, session})
    {:cont, socket}
  end

  test "both raw mounts halt before parsing and do not consume unrelated streams" do
    TestEnv.put_env_on_exit(:goodbase_web, :pre_parser_plugs, [])
    raw = row(:pre_parser_plug, %{prefixes: ["/whip", "/whep"]})

    Plugins.with_candidate(catalog([raw]), fn ->
      for path <- ["/whip", "/whep/id"] do
        assert EndpointPlugs.call(conn(:post, path, "stream"), []).halted
        assert_received {:raw, "stream"}
        refute_received {:raw, _}
      end

      for path <- ["/other", "/whipper", "/whip%2fid", "/whip/id%5Cmore"] do
        conn = EndpointPlugs.call(conn(:post, path, "stream"), [])
        refute conn.halted
        assert {:ok, "stream", _} = Plug.Conn.read_body(conn)
      end
    end)
  end

  test "browser and mount callbacks see sessions once and honor overrides" do
    TestEnv.put_env_on_exit(:goodbase_web, :browser_plugs, [])
    TestEnv.put_env_on_exit(:goodbase_web, :account_on_mount, [])

    Plugins.with_candidate(catalog([row(:browser_plug, %{}), row(:account_on_mount, %{})]), fn ->
      conn = init_test_session(conn(:get, "/"), user: 42)
      BrowserPlugs.call(conn, [])
      assert_received {:session, 42}
      assert {:cont, :socket} = PluginEndpoint.on_mount(:default, %{}, %{"id" => 2}, :socket)
      assert_received {:mount, %{"id" => 2}}
      Application.put_env(:goodbase_web, :browser_plugs, demo: false)
      Application.put_env(:goodbase_web, :account_on_mount, demo: __MODULE__)
      BrowserPlugs.call(conn, [])
      PluginEndpoint.on_mount(:default, %{}, %{}, :socket)
      refute_received {:session, _}
      refute_received {:mount, _}
    end)
  end

  def join(_, _, socket), do: {:ok, socket}

  test "resource namespaces resolve delegates without bypassing policy on join" do
    channel = %{
      row(:channel, %{namespace: "changes", policy: :resource})
      | policy_actions: %{authorize: __MODULE__}
    }

    Plugins.with_candidate(catalog([channel]), fn ->
      assert AppChannel.channel_module("changes") == __MODULE__
      assert {:error, _} = AppChannel.join("app:changes:foreign:items", %{}, %Phoenix.Socket{})
    end)
  end

  def authorize(_, _), do: :error

  test "socket metadata must exactly match admitted ownership and host transport policy" do
    row = row(:socket, %{path: "/demo/ws", profile: :guest})
    mounts = [{"demo", "demo", "/demo/ws", __MODULE__, :guest}]
    assert :ok = PluginEndpoint.verify_sockets!(catalog([row]), mounts)
    assert_raise ArgumentError, fn -> PluginEndpoint.verify_sockets!(catalog([]), mounts) end
    assert_raise ArgumentError, fn -> PluginEndpoint.verify_sockets!(catalog([row]), []) end

    assert_raise ArgumentError, fn ->
      PluginEndpoint.verify_sockets!(catalog([row]), mounts ++ mounts)
    end

    for {path, profile} <- [
          {"/live/ws", :guest},
          {"/api/v1/socket", :member},
          {"/demo/ws", false}
        ] do
      assert_raise ArgumentError, fn -> PluginEndpoint.socket_options!(path, profile) end
    end
  end

  @tag :tmp_dir
  test "UI without explicit assets contributes sources and removal clears them", %{tmp_dir: out} do
    Assets.generate!(
      catalog([row(:root_head, %{function: :render})]),
      %{demo: Path.join(out, "dep")},
      out
    )

    assert File.read!(Path.join(out, "plugins.css")) =~ "@source \"./dep/lib\""
    Assets.generate!(catalog([]), %{}, out)
    assert File.read!(Path.join(out, "plugins.css")) == ""
  end

  def render(assigns) do
    ~H"""
    <script nonce={@conn.assigns.csp_nonce} data-title={@conn.assigns.title}>
    </script>
    """
  end

  test "root slots preserve nonce and escaping, and a host override wins by key" do
    conn =
      conn(:get, "/") |> Plug.Conn.assign(:csp_nonce, "once") |> Plug.Conn.assign(:title, "<tag>")

    for key <- [:root_head, :root_body] do
      TestEnv.put_env_on_exit(:goodbase_web, key, [])
      component = Function.capture(GoodBaseWeb.Layouts, key, 1)

      Plugins.with_candidate(catalog([row(key, %{function: :render})]), fn ->
        html = render_component(component, conn: conn)
        assert html =~ ~s(nonce="once")
        assert html =~ "&lt;tag&gt;"
        Application.put_env(:goodbase_web, key, demo: false)
        refute render_component(component, conn: conn) =~ "<script"
      end)

      assert_raise ArgumentError, fn ->
        PluginEndpoint.validate!(row(key, %{function: "<script>"}))
      end
    end
  end

  test "boot checks the relocated raw mount against native and host paths" do
    early = row(:pre_parser_plug, %{prefix: "/default"})
    socket = row(:socket, %{path: "/signal", profile: :member})
    candidate = catalog([early, socket])
    assert :ok = PluginEndpoint.validate_paths!(candidate, %{{"demo", "demo"} => "/custom"})

    for path <- ["/signal/session", "/live", "/users/log-in", "/../path"] do
      assert_raise ArgumentError, fn ->
        PluginEndpoint.validate_paths!(candidate, %{{"demo", "demo"} => path})
      end
    end
  end

  @tag capture_log: true
  test "both socket profiles reject foreign origins" do
    TestEnv.put_env_on_exit(:goodbase_web, :cors_origins, ["https://guest.example"])

    for profile <- [:guest, :member] do
      opts = PluginEndpoint.socket_options!("/demo", profile)
      assert opts[:longpoll] == false

      for origin <- ["https://foreign.example", "https://guest.example"] do
        conn = conn(:get, "/demo/websocket") |> Plug.Conn.put_req_header("origin", origin)

        checked =
          Transport.check_origin(
            conn,
            __MODULE__,
            GoodBaseWeb.Endpoint,
            opts[:websocket]
          )

        assert checked.halted == (profile == :member or origin != "https://guest.example")
      end
    end
  end

  test "boot freezes the configured path and rejects a later conflicting setting" do
    previous = :persistent_term.get(PluginEndpoint, nil)

    on_exit(fn ->
      if previous,
        do: :persistent_term.put(PluginEndpoint, previous),
        else: :persistent_term.erase(PluginEndpoint)
    end)

    TestEnv.put_env_on_exit(:goodbase_web, :pre_parser_plugs, [])
    TestEnv.put_env_on_exit(:goodbase_web, :example_mount, "/custom")

    cat =
      catalog([row(:pre_parser_plug, %{prefix: "/default"})], %{
        mounts: %{"demo" => {:goodbase_web, :example_mount, "/default"}}
      })

    Plugins.with_candidate(cat, fn ->
      assert :ok = PluginEndpoint.boot!()
      Application.put_env(:goodbase_web, :example_mount, "/live")
      assert_raise ArgumentError, fn -> PluginEndpoint.boot!() end
      assert EndpointPlugs.call(conn(:post, "/custom/stream", "data"), []).halted
      refute EndpointPlugs.call(conn(:post, "/default", "data"), []).halted
    end)
  end

  test "configured_sockets collects sockets from :extra_plugins and rejects conflicts" do
    first = %{id: "a.one", sockets: [{"member", "/ws/one", __MODULE__, :member}]}
    second = %{id: "b.two", sockets: [{"guest", "/ws/two", __MODULE__, :guest}]}

    assert [
             {"a.one", "member", "/ws/one", __MODULE__, :member},
             {"b.two", "guest", "/ws/two", __MODULE__, :guest}
           ] == PluginEndpoint.configured_sockets([a: first, disabled: false, b: second], [])

    dup_path = %{id: "c.three", sockets: [{"other", "/ws/one", __MODULE__, :member}]}

    assert_raise ArgumentError, ~r/conflicting plugin socket path/, fn ->
      PluginEndpoint.configured_sockets([a: first, c: dup_path], [])
    end

    assert_raise ArgumentError, ~r/conflicting plugin socket ownership/, fn ->
      PluginEndpoint.configured_sockets([a: first], admitted: [first])
    end
  end

  test "disabled installation refuses pre-parser plugs, browser plugs, layout slots, and sockets" do
    TestEnv.put_env_on_exit(:goodbase_web, :pre_parser_plugs, [])
    TestEnv.put_env_on_exit(:goodbase_web, :browser_plugs, [])
    TestEnv.put_env_on_exit(:goodbase_web, :root_head, [])

    rows = [
      row(:pre_parser_plug, %{prefix: "/pgrest"}),
      row(:browser_plug, %{}),
      row(:root_head, %{function: :render})
    ]

    Plugins.with_candidate(catalog(rows), fn ->
      assert EndpointPlugs.call(conn(:post, "/pgrest/items", "data"), []).halted
      assert_received {:raw, "data"}
      assert PluginEndpoint.socket_enabled?("demo", :demo)
      assert length(PluginEndpoint.components(:root_head)) == 1
      assert length(BrowserPlugs.native()) == 1

      # Disable the installation in DB
      Repo.update_all(from(i in Installation, where: i.plugin_id == "demo"),
        set: [enabled: false, status: :disabled]
      )

      Cache.evict_installation("demo")

      refute EndpointPlugs.call(conn(:post, "/pgrest/items", "data"), []).halted
      refute_received {:raw, _}
      refute PluginEndpoint.socket_enabled?("demo", :demo)
      assert PluginEndpoint.components(:root_head) == []
      assert BrowserPlugs.native() == []
    end)
  end

  defmodule UI do
    alias Phoenix.LiveView.ColocatedAssets.Entry

    def __phoenix_macro_components__ do
      %{
        Phoenix.LiveView.ColocatedHook => [
          %Entry{filename: "picker.js", data: %{key: "hooks", name: "Demo.Picker"}}
        ]
      }
    end
  end

  @tag :tmp_dir
  test "compiled hooks merge with explicit exports, reject conflicts and disappear on removal", %{
    tmp_dir: out
  } do
    app = :demo_colocated_ui
    :ok = :application.load({:application, app, [vsn: ~c"1.0.0", modules: [UI]]})

    dir =
      Path.join([Mix.Project.build_path(), "phoenix-colocated", Atom.to_string(app), inspect(UI)])

    File.mkdir_p!(dir)
    file = Path.join(dir, "picker.js")

    on_exit(fn ->
      Application.unload(app)
      File.rm(file)
    end)

    File.write!(file, "export default {mounted() {}}")

    generate = fn name ->
      File.write!(Path.join(out, name), "export default {}")
      assets = row(:assets, %{js: [name], css: []})
      installed = put_in(catalog([assets]), [:by_id, "demo", :app], app)
      Assets.generate!(installed, %{app => out}, out)
    end

    host_hook =
      for mod <- Application.spec(:goodbase_web, :modules),
          {_, data} <- MacroComponent.get_data(mod),
          %{data: %{key: "hooks", name: name}} <- data,
          do: name

    assert_raise ArgumentError, ~r/duplicate hook/, fn -> generate.(hd(host_hook) <> ".js") end

    generate.("Explicit.js")
    path = Path.join(out, "hooks.js")
    assert File.read!(path) =~ "Demo.Picker"
    assert File.read!(path) =~ "Explicit"

    assert_raise ArgumentError, ~r/duplicate hook Demo.Picker/, fn ->
      generate.("Demo.Picker.js")
    end

    Assets.generate!(catalog([]), %{}, out)
    refute File.read!(path) =~ "Demo.Picker"
  end
end
