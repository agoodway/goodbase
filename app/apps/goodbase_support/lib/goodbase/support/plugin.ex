defmodule GoodBase.Support.Plugin do
  @moduledoc "Installation-wide support portal, visitor widget and reminder consumers."
  @behaviour GoodBase.PgFlow.PluginGroup
  alias GoodBase.{Support, SupportWeb}

  @account "/dashboard/accounts/:account_slug/support"
  @workload {:goodbase_support, :reminders}

  @doc "Public tables stay with GoodBase.Repo."
  def manifest do
    %{
      "format" => 1,
      "id" => "goodbase.support",
      "version" => to_string(Application.spec(:goodbase_support, :vsn)),
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  @doc false
  def handle(_, _, _, _), do: {:error, :unavailable}

  @doc "Only the original OTP application owns standalone job handlers."
  def handler(authorized, legacy) do
    case Application.spec(:goodbase_support, :mod) do
      {Support.Application, _} -> legacy
      _ -> authorized
    end
  end

  @impl true
  def definitions do
    jobs = [Support.Reminders.SweepJob, Support.Reminders.DeliverJob]
    %{dynamic: Enum.map(jobs, &{&1, [scope: :installation]}), jobs: [], flows: []}
  end

  @doc "Declare the always-on node runtime independently of reminder selection."
  def registrations do
    unless Application.spec(:goodbase_support, :mod) in [nil, []] do
      raise ArgumentError, "support already has an OTP application owner"
    end

    [
      row(:workload_source, %{module: Support.Application}),
      row(:pgflow_group, %{module: __MODULE__, workload: @workload}),
      row(:runtime, %{scope: :node, startup: :required, supervisor: Support.Supervisor}),
      row(
        :runtime,
        %{
          scope: :node,
          startup: :required,
          workload: @workload,
          supervisor: Support.Reminders.Workers
        },
        "reminders"
      ),
      row(:hook_source, %{module: Support.Lifecycle}),
      row(:permission_feature, %{module: Support.Permissions}),
      row(:notification_source, %{module: Support.Notifications}),
      row(:email_template_source, %{module: Support.EmailTemplates}),
      row(:feature_flag_source, %{module: Support.FeatureFlagSource}),
      row(:storage_uploader, %{module: Support.Storage.Screenshots}, "support_screenshots"),
      row(:storage_uploader, %{module: Support.Storage.Attachments}, "support_attachments"),
      row(:browser_plug, %{module: SupportWeb.VisitorCookiePlug}, "support_visitor"),
      row(:root_body, %{module: SupportWeb.Widget, function: :launcher}, "support_widget"),
      row(:admin_router, %{module: SupportWeb.AdminRouter, prefix: "/admin/support"}),
      row(:admin_navigation, %{item: :support, path: "/admin/support", label: "Support"}),
      %{
        kind: :browser_router,
        key: "support",
        capability: "browse",
        owns: true,
        options: %{module: SupportWeb.AccountRouter, prefix: @account}
      },
      %{
        kind: :navigation,
        key: "support",
        capability: "browse",
        options: %{
          section: :account,
          item: :support,
          label: "Support",
          icon: "hero-lifebuoy",
          path: @account,
          permission: "support:view"
        }
      },
      %{
        kind: :mcp_component,
        key: "support",
        capability: "tools",
        owns: true,
        options: %{module: Support.MCP.AdminTools, policy: "access"}
      }
    ]
  end

  defp row(kind, options, key \\ "support"),
    do: %{kind: kind, key: key, capability: nil, options: options}
end
