defmodule GoodBaseWeb.ExtensionsTest do
  use GoodBaseWeb.ConnCase, async: false

  import Phoenix.LiveViewTest, only: [live: 2, has_element?: 3]
  alias GoodBaseWeb.{ApiAccess, ApiSpec, UserAuth}
  alias GoodBaseWeb.Plugs.CacheBody
  alias OpenApiSpex.Plug.Cache

  defmodule Reports do
    use GoodBaseWeb, :controller
    use GoodBaseWeb.ApiAccess
    access(:index, scope: "reports:view", permission: nil)
    def index(conn, _), do: json(conn, %{})
  end

  test "a custom grant is checked against its channel at boot" do
    routes = [%{verb: :get, path: "/api/v1/reports", plug: Reports, plug_opts: :index}]
    assert {:error, _} = ApiAccess.validate_routes(routes)

    grant = %{name: "reports:view", targets: [:service_credential], label: "Reports"}
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_oauth_scopes, reports: grant)
    assert {:error, _} = ApiAccess.validate_routes(routes)

    Application.put_env(:goodbase, :extra_oauth_scopes, reports: %{grant | targets: [:api]})
    assert :ok = ApiAccess.validate_routes(routes)
    assert %{scope: "reports:view"} = ApiAccess.rule(Reports, :index)
  end

  defp configure(key, value) do
    previous = Application.fetch_env(:goodbase_web, key)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:goodbase_web, key, old)
        :error -> Application.delete_env(:goodbase_web, key)
      end
    end)

    Application.put_env(:goodbase_web, key, value)
  end

  defmodule PageLive do
    use GoodBaseWeb, :live_view

    def render(assigns) do
      ~H"""
      <p>Extra page {@current_scope && @current_scope.user.email} {assigns[:hook]}</p>
      """
    end
  end

  defmodule Browser do
    use GoodBaseWeb.BrowserRouter

    public_scope false do
      live "/pricing", PageLive, :index
      live "/users/log-in", PageLive, :index
    end

    authenticated_user_scope false do
      live "/profile", PageLive, :index
    end
  end

  def on_mount(arg, _, _, socket), do: {:cont, Phoenix.Component.assign(socket, :hook, arg)}

  test "public router preserves upstream precedence and runs mount hooks", %{conn: conn} do
    configure(:extra_public_browser_routers, disabled: false, app: Browser)
    configure(:public_on_mount, app: {__MODULE__, "welcome"})
    assert {:ok, _, html} = live(conn, "/pricing")
    assert html =~ "Extra page"
    assert html =~ "welcome"
    refute html_response(get(conn, "/users/log-in"), 200) =~ "Extra page"
    assert redirected_to(get(conn, "/profile")) == "/users/log-in"
    user = GoodBase.AccountsFixtures.user_fixture()
    assert {:ok, _, html} = live(log_in_user(conn, user), "/profile")
    assert html =~ user.email
  end

  test "configurable auth paths", %{conn: conn} do
    configure(:auth_redirects, signed_in: "/profile", signed_out: "/bye", no_accounts: "/welcome")
    assert UserAuth.signed_in_path(conn) == "/profile"
    assert redirected_to(delete(conn, "/users/log-out")) == "/bye"

    assert redirected_to(
             get(log_in_user(conn, GoodBase.AccountsFixtures.user_fixture()), "/dashboard")
           ) == "/welcome"
  end

  def section(%{user: user}), do: "Profile #{user.email}"
  def section(%{account: account}), do: "Billing #{account.slug}"
  def legal(%{form: _}), do: "Terms and conditions"

  test "profile, membership and registration slots", %{conn: conn} do
    configure(:registration_components, in_form: {__MODULE__, :legal})
    assert {:ok, view, _} = live(conn, "/users/register")
    assert has_element?(view, "#registration_form", "Terms and conditions")
    sections = [extra: [label: "Extra", component: {__MODULE__, :section}], hidden: false]
    configure(:user_settings_sections, sections)
    configure(:admin_user_sections, sections)
    configure(:account_settings_sections, sections)
    user = GoodBase.AccountsFixtures.user_fixture()
    account = GoodBase.AccountsFixtures.account_fixture()
    GoodBase.AccountsFixtures.account_user_fixture(user, account, :admin)
    signed = log_in_user(conn, user)
    assert {:ok, _, html} = live(signed, "/users/settings")
    assert html =~ "Profile #{user.email}"
    assert {:ok, _, html} = live(signed, "/dashboard/accounts/#{account.slug}/settings")
    assert html =~ "Billing #{account.slug}"
    admin = log_in_user(conn, GoodBase.AccountsFixtures.superadmin_fixture())
    assert {:ok, _, html} = live(admin, "/admin/users/#{user.id}")
    assert html =~ "Profile #{user.email}"
    assert html =~ account.name
  end

  test "admin changes recheck access even after the page was opened", %{conn: conn} do
    admin = GoodBase.AccountsFixtures.superadmin_fixture()
    user = GoodBase.AccountsFixtures.user_fixture()
    assert {:ok, view, _} = live(log_in_user(conn, admin), "/admin/users/#{user.id}")
    Phoenix.LiveViewTest.render_click(view, "ask")
    Phoenix.LiveViewTest.render_click(view, "change_access")
    assert GoodBase.Accounts.get_user!(user.id).superadmin
    {:ok, _} = GoodBase.Accounts.set_superadmin(admin, false)
    Phoenix.LiveViewTest.render_click(view, "ask")
    Phoenix.LiveViewTest.render_click(view, "change_access")
    assert GoodBase.Accounts.get_user!(user.id).superadmin
  end

  defmodule HealthController do
    use GoodBaseWeb, :controller
    use OpenApiSpex.ControllerSpecs
    use GoodBaseWeb.ApiAccess
    access(:health, public: true)
    operation(:health, summary: "Health", responses: [ok: "Healthy"])
    def health(conn, _), do: json(conn, %{ok: true})
  end

  defmodule API do
    import Phoenix.ConnTest, only: []
    use GoodBaseWeb.ApiRouter

    scope "/api/v1" do
      pipe_through :api_authenticated
      get "/health", HealthController, :health
    end
  end

  defmodule Wildcard do
    import Phoenix.ConnTest, only: []
    use GoodBaseWeb.ApiRouter
    get "/*path", GoodBaseWeb.PageController, :home
  end

  test "a sibling catch-all outside validated API prefixes cannot serve an API request", %{
    conn: conn
  } do
    configure(:api_router, Wildcard)
    assert get(conn, "/api/v1/unknown").status == 404
  end

  test "only explicit public API actions skip bearer auth", %{conn: conn} do
    configure(:api_router, UserAppWeb.ApiRouter)
    configure(:extra_api_routers, hidden: false, app: API)
    configure(ApiSpec, version: "2.0", description: "API docs")
    configure(:cors_origins, ["https://app.example"])
    configure(:cors_headers, ["X-Trace"])
    configure(:cors_expose_headers, ["X-Report"])
    on_exit(fn -> Cache.adapter().erase(ApiSpec) end)
    assert :ok = ApiAccess.validate_routes!()

    assert_raise ArgumentError, ~r/no access rule/, fn ->
      ApiAccess.validate_routes!([
        %{verb: :get, path: "/other", plug: HealthController, plug_opts: :other}
      ])
    end

    conn = put_req_header(conn, "origin", "https://app.example")
    response = get(conn, "/api/v1/health")
    assert json_response(response, 200) == %{"ok" => true}
    assert [exposed] = get_resp_header(response, "access-control-expose-headers")
    assert exposed =~ "X-Report"

    preflight =
      conn |> put_req_header("access-control-request-method", "GET") |> options("/api/v1/health")

    assert [allowed] = get_resp_header(preflight, "access-control-allow-headers")
    assert allowed =~ "X-Trace"
    assert get(conn, "/api/v1/widgets").status == 401
    spec = ApiSpec.spec()
    assert spec.paths["/api/v1/health"].get.security == []
    assert spec.paths["/api/v1/widgets"].get
    assert spec.info.version == "2.0"
    assert spec.info.description == "API docs"
  end

  defmodule Receiver do
    import Plug.Conn
    def init(opts), do: opts
    def call(conn, :pass), do: put_resp_header(conn, "x-visited", "yes")
    def call(conn, :capture), do: send_resp(conn, 200, conn.assigns[:raw_body] || "verified")
  end

  test "ordered webhook receivers and custom raw paths", %{conn: conn} do
    configure(:extra_webhook_receivers,
      first: {:all, Receiver, :pass},
      other: false,
      app: {"demo", Receiver, :capture}
    )

    response = get(conn, "/webhooks/in/demo/check")
    assert response.resp_body == "verified"
    assert get_resp_header(response, "x-visited") == ["yes"]
    assert get(conn, "/webhooks/in/democracy").status == 404
    body = ~s({"value":  3})

    assert post(
             put_req_header(conn, "content-type", "application/json"),
             "/webhooks/in/demo",
             body
           ).resp_body == body

    configure(:cache_body_paths, [{"PUT", "/custom"}])

    assert {:ok, ^body, read} =
             CacheBody.read_body(Plug.Test.conn(:put, "/custom", body), [])

    assert read.assigns.raw_body == body
  end

  def fallback(conn, {:error, :gone}), do: send_resp(conn, 410, "gone")
  def fallback(_, _), do: :unhandled

  test "post-session and API plugs and fallback handlers", %{conn: conn} do
    configure(:post_session_plugs, app: {Receiver, :pass})
    assert get_resp_header(get(conn, "/"), "x-visited") == ["yes"]
    configure(:post_session_plugs, app: false)
    configure(:api_plugs, app: {Receiver, :pass})
    assert get_resp_header(get(conn, "/api/v1/me"), "x-visited") == ["yes"]
    configure(:fallback_error_handler, {__MODULE__, :fallback})
    conn = Phoenix.Controller.put_format(conn, "json")
    assert GoodBaseWeb.FallbackController.call(conn, {:error, :gone}).status == 410
    assert GoodBaseWeb.FallbackController.call(conn, {:error, :conflict}).status == 409
  end

  def head(%{conn: %{request_path: path}, page_title: _}), do: "Head path " <> path
  def widget(_), do: "Fixture widget"

  test "brand and public slots receive request context", %{conn: conn} do
    configure(:brand,
      favicon: "/custom.ico",
      logo: "/day.svg",
      logo_dark: "/night.svg",
      title_suffix: " · Sample"
    )

    configure(:root_head, app: {__MODULE__, :head})

    for key <- [:root_banner, :public_nav, :public_footer],
        do: configure(key, app: {__MODULE__, :widget})

    html = html_response(get(conn, "/users/log-in"), 200)
    assert html =~ "Head path /users/log-in"
    assert html =~ "/custom.ico"
    assert html =~ "/night.svg"
    assert html =~ " · Sample"
    assert length(String.split(html, "Fixture widget")) == 4
  end

  defmodule Outgoing do
    use GoodBaseWeb, :channel
    intercept ["filtered"]
    @impl true
    def join(_, _, socket), do: {:ok, socket}
    @impl true
    def handle_out("filtered", _, socket),
      do: {:noreply, Phoenix.Socket.assign(socket, :filtered, true)}
  end

  test "keyword channel registration includes outgoing intercepts" do
    configure(:api_channels, disabled: false, example: Outgoing)
    assert "filtered" in GoodBaseWeb.AppChannel.__intercepts__()
    assert {:ok, socket} = GoodBaseWeb.AppChannel.join("app:example:1", %{}, %Phoenix.Socket{})
    assert {:noreply, updated} = GoodBaseWeb.AppChannel.handle_out("filtered", %{}, socket)
    assert updated.assigns.filtered
  end

  def measure(pid), do: send(pid, :measured)

  test "periodic telemetry can register after startup without duplicates" do
    alias GoodBaseWeb.Telemetry
    on_exit(&Telemetry.reset_periodic_measurements/0)

    for _ <- 1..2,
        do: Telemetry.register_periodic_measurements([{__MODULE__, :measure, [self()]}])

    Telemetry.run_periodic_measurements()
    assert_received :measured
    refute_received :measured
  end
end
