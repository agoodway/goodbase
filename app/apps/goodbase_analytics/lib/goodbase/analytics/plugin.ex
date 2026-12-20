defmodule GoodBase.Analytics.Plugin do
  @moduledoc "Analytics library entry for installation-wide native admission."
  alias GoodBase.{Analytics, AnalyticsWeb}

  @account "/dashboard/accounts/:account_slug/analytics"
  @admin "/admin/analytics"

  @doc "Public migrations remain owned by the package repo configuration."
  def manifest do
    %{
      "format" => 1,
      "id" => "goodbase.analytics",
      "version" => to_string(Application.spec(:goodbase_analytics, :vsn)),
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  @doc false
  def handle(_, _, _, _), do: {:error, :unavailable}

  @doc "Native contributions. Identity runs independently of the queue selector."
  def registrations do
    [
      row(:workload_source, %{module: Analytics.Application}),
      row(:pgflow_group, %{module: Analytics.Flows, workload: :goodbase_analytics}),
      row(:runtime, %{scope: :node, startup: :required, supervisor: Analytics.IdentityOwner}),
      row(:browser_plug, %{module: AnalyticsWeb.Tracking}),
      row(:pre_parser_plug, %{module: AnalyticsWeb.Beacon, prefix: "/ga/t"}, "analytics_beacon"),
      row(:pre_parser_plug, %{module: AnalyticsWeb.Scripts, prefix: "/ga/js"}, "analytics_js"),
      row(:root_head, %{module: AnalyticsWeb.Head, function: :script}),
      row(:account_on_mount, %{module: AnalyticsWeb.AccountTracking}),
      row(:permission_feature, %{module: Analytics.Permissions}),
      row(:admin_router, %{module: AnalyticsWeb.AdminRouter, prefix: @admin}),
      row(:admin_navigation, %{item: :analytics, label: "Analytics", path: @admin}),
      %{
        kind: :browser_router,
        key: "analytics",
        capability: "browse",
        owns: true,
        options: %{module: AnalyticsWeb.AccountRouter, prefix: @account}
      },
      %{
        kind: :navigation,
        key: "analytics",
        capability: "browse",
        options: %{
          section: :account,
          item: :analytics,
          label: "Analytics",
          icon: "hero-chart-bar",
          path: @account,
          permission: "analytics:view"
        }
      },
      %{
        kind: :mcp_component,
        key: "analytics",
        capability: "tools",
        owns: true,
        options: %{module: Analytics.MCP.AdminTools, policy: "access"}
      }
    ]
  end

  defp row(kind, options, key \\ "analytics"),
    do: %{kind: kind, key: key, capability: nil, options: options}
end
