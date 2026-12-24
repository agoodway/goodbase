defmodule GoodBase.Analytics.MCPToolsTest do
  # Not async: GoodAnalytics' processes share the test's connection and admin_server is global.
  use GoodBaseWeb.MCPCase, async: false

  import GoodBase.MCPEnv, only: [put_admin_mcp_server: 1]

  alias GoodBase.Accounts.Scope
  alias GoodBase.Analytics
  alias GoodBase.Analytics.MCP.AdminServer

  setup do
    put_admin_mcp_server(AdminServer)
    superadmin = superadmin_fixture()
    read_token = admin_access_token(superadmin, scope: "mcp:read")
    %{read_token: read_token}
  end

  test "tools/list exposes the default admin tools", %{read_token: token} do
    names =
      build_conn()
      |> post_admin_mcp(token, request(1, "tools/list"))
      |> json_response(200)
      |> get_in(["result", "tools"])
      |> Enum.map(& &1["name"])

    for name <- ~w(
          whoami
          query_account_profiles
          list_debug_log_events
          get_workflows_overview
          list_settings
          list_feature_flags
          list_users
        ) do
      assert name in names, name
    end
  end

  test "tools/list exposes read-only Analytics admin tools", %{read_token: token} do
    tools =
      build_conn()
      |> post_admin_mcp(token, request(1, "tools/list"))
      |> json_response(200)
      |> get_in(["result", "tools"])
      |> Map.new(&{&1["name"], &1})

    for name <- ~w(get_analytics_report get_analytics_timeseries) do
      assert tools[name]["annotations"]["readOnlyHint"] == true, name
    end
  end

  test "get_analytics_report and get_analytics_timeseries isolate app vs account workspaces", %{
    read_token: token
  } do
    member = user_fixture()
    account = account_fixture(%{name: "Analytics Co", slug: "analytics-co"})
    account_user_fixture(member, account, :member)

    app_scope = Scope.for_user(member)
    :ok = Analytics.track(app_scope, "report_exported")
    :ok = Analytics.track(app_scope, "report_exported")
    :ok = Analytics.track(app_scope, "invite_sent")

    :ok =
      Analytics.track_account_copy(account_scope_fixture(member, account), "custom", %{
        event_name: "account_only"
      })

    app_report = call_admin_tool(token, "get_analytics_report", %{"range" => "7d"})
    assert app_report["workspace"] == "app"
    assert app_report["account_slug"] == nil
    assert app_report["range"] == "7d"
    assert app_report["kpis"]["visitors"] >= 1

    assert app_report["events"] == [
             %{"label" => "report_exported", "value" => 2},
             %{"label" => "invite_sent", "value" => 1}
           ]

    account_report =
      call_admin_tool(token, "get_analytics_report", %{
        "range" => "30d",
        "account_slug" => " analytics-co ",
        "top" => 5
      })

    assert account_report["workspace"] == "account"
    assert account_report["account_slug"] == "analytics-co"
    assert account_report["events"] == [%{"label" => "account_only", "value" => 1}]

    series_7d =
      call_admin_tool(token, "get_analytics_timeseries", %{
        "metric" => "events",
        "range" => "7d"
      })

    assert series_7d["interval"] == "1d"
    assert length(series_7d["points"]) == 7
    assert List.last(series_7d["points"])["value"] == 3

    series_90d =
      call_admin_tool(token, "get_analytics_timeseries", %{
        "metric" => "events",
        "range" => "90d",
        "account_slug" => "analytics-co"
      })

    assert series_90d["interval"] == "1w"
    assert series_90d["workspace"] == "account"
    assert Enum.sum(Enum.map(series_90d["points"], & &1["value"])) == 1

    for {tool_name, slug} <- [
          {"get_analytics_report", "missing-slug"},
          {"get_analytics_timeseries", "bad\0slug"}
        ] do
      conn =
        post_admin_mcp(build_conn(), token, call(tool_name, 1, %{"account_slug" => slug}))

      body = json_response(conn, 200)
      assert body["result"]["isError"] == true
      assert hd(body["result"]["content"])["text"] =~ "Account not found"
    end
  end
end
