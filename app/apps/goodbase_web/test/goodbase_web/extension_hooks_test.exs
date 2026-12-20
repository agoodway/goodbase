defmodule GoodBaseWeb.ExtensionHooksTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBaseWeb.{AppChannel, LiveDashboard}

  defmodule FakeExtraChannel do
    use Phoenix.Channel

    @impl true
    def join(_topic, _params, socket), do: {:ok, socket}
  end

  defmodule FakeUserChannel do
    use Phoenix.Channel

    @impl true
    def join(_topic, _params, socket), do: {:ok, socket}
  end

  defmodule FakeDashboardPage do
    @moduledoc false
  end

  setup do
    keys = [
      :browser_router,
      :extra_browser_routers,
      :pre_parser_plugs,
      :root_head,
      :admin_nav,
      :api_channels,
      :extra_api_channels,
      :extra_live_dashboard_pages
    ]

    restore = for key <- keys, do: {key, Application.fetch_env(:goodbase_web, key)}

    on_exit(fn ->
      for {key, previous} <- restore do
        case previous do
          {:ok, value} -> Application.put_env(:goodbase_web, key, value)
          :error -> Application.delete_env(:goodbase_web, key)
        end
      end
    end)

    :ok
  end

  describe "extra_browser_routers" do
    test "serves routes alongside the user app's :browser_router", %{conn: conn} do
      Application.put_env(:goodbase_web, :browser_router, UserAppWeb.Router)

      Application.put_env(:goodbase_web, :extra_browser_routers,
        disabled: false,
        missing: NonExistentRouterMod,
        extra: UserAppWeb.ExtraRouter
      )

      superadmin = superadmin_fixture()
      authed = log_in_user(conn, superadmin)

      {:ok, view1, _html} = live(authed, "/admin/billing")
      assert has_element?(view1, "#billing-page")

      {:ok, view2, _html} = live(authed, "/admin/extra-billing")
      assert has_element?(view2, "#billing-page")
    end

    test "returns 404 when neither user nor extra routers match", %{conn: conn} do
      Application.put_env(:goodbase_web, :extra_browser_routers, extra: UserAppWeb.ExtraRouter)

      resp = conn |> log_in_user(superadmin_fixture()) |> get("/admin/does-not-exist")
      assert resp.status == 404
    end
  end

  describe "pre_parser_plugs" do
    test "runs before Plug.Parsers and stops when a plug halts", %{conn: conn} do
      Application.put_env(:goodbase_web, :pre_parser_plugs,
        disabled: false,
        missing: {NonExistentPlugMod, []},
        first: {UserAppWeb.PreParserPlug, tag: "alpha"}
      )

      raw = ~s({"hello":"world"})

      resp =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/_test_pre_parser", raw)

      assert json_response(resp, 200) == %{"tag" => "alpha", "raw_body" => raw}
    end

    test "passes non-halted requests through to the rest of the endpoint", %{conn: conn} do
      Application.put_env(:goodbase_web, :pre_parser_plugs,
        header: {UserAppWeb.PreParserPlug, tag: "ok"}
      )

      resp = get(conn, "/")
      assert resp.status == 200
      assert get_resp_header(resp, "x-pre-parser-seen") == ["ok"]
    end
  end

  describe "Layouts.root_head/1" do
    test "renders configured head components and skips disabled or missing entries", %{conn: conn} do
      Application.put_env(:goodbase_web, :root_head,
        disabled: false,
        missing: {UserAppWeb.TopBar, :no_such_fun},
        meta: {UserAppWeb.TopBar, :head_meta}
      )

      user = user_fixture()
      html = conn |> log_in_user(user) |> get("/") |> html_response(200)

      meta =
        html
        |> LazyHTML.from_document()
        |> LazyHTML.query(~s|head meta[name="user-app-head"]|)

      assert LazyHTML.attribute(meta, "content") == [user.email]
    end
  end

  describe "AppChannel :extra_api_channels" do
    test "resolves keyword-keyed :extra_api_channels and supports disabling with false" do
      Application.put_env(:goodbase_web, :extra_api_channels,
        alpha: FakeExtraChannel,
        beta: FakeExtraChannel,
        beta: false
      )

      Application.put_env(:goodbase_web, :api_channels, %{})

      assert AppChannel.channel_module("alpha") == FakeExtraChannel
      assert AppChannel.channel_module("beta") == nil
    end

    test "lets user :api_channels override or disable :extra_api_channels" do
      Application.put_env(:goodbase_web, :extra_api_channels,
        alpha: FakeExtraChannel,
        gamma: FakeExtraChannel
      )

      Application.put_env(:goodbase_web, :api_channels, %{
        "alpha" => FakeUserChannel,
        "gamma" => false
      })

      assert AppChannel.channel_module("alpha") == FakeUserChannel
      assert AppChannel.channel_module("gamma") == nil
    end
  end

  describe "LiveDashboard.additional_pages/1" do
    test "normalizes module and {module, opts} entries and drops false/nil entries" do
      pages =
        LiveDashboard.additional_pages(
          first: FakeDashboardPage,
          second: {FakeDashboardPage, [title: "Custom"]},
          dropped: FakeDashboardPage,
          dropped: false,
          ignored: nil
        )

      assert pages == [
               first: FakeDashboardPage,
               second: {FakeDashboardPage, [title: "Custom"]}
             ]
    end

    test "raises ArgumentError on invalid page specs" do
      assert_raise ArgumentError, ~r/invalid :extra_live_dashboard_pages entry/, fn ->
        LiveDashboard.additional_pages(bad: "not_a_module")
      end
    end
  end
end
