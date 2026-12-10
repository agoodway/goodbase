defmodule GoodBase.Issues.SettingsSource do
  @moduledoc """
  `GoodBase.Settings.Source` for `apps/goodbase_issues`, exposing runtime error
  tracking toggles and local retention length at `/admin/settings`.
  """
  @behaviour GoodBase.Settings.Source

  alias GoodBase.Settings.Setting

  @impl true
  def key, do: "issues"

  @impl true
  def name, do: "Error tracking"

  @impl true
  def description,
    do: "Server and browser error capture, GoodIssues Cloud forwarding and retention."

  @impl true
  def settings do
    [
      %Setting{
        key: "issues:local_enabled",
        label: "Store errors locally",
        description:
          "Capture server and browser errors in Postgres and show them at /admin/errors.",
        type: :boolean,
        default: true,
        config: [:goodbase_issues, :local_enabled],
        env: "ISSUES_LOCAL_ENABLED",
        on_change: &GoodBase.Issues.Supervisor.sync/0
      },
      %Setting{
        key: "issues:browser_enabled",
        label: "Capture browser errors",
        description: "Inject the browser error reporter and accept beacons at /gi/errors.",
        type: :boolean,
        default: true,
        config: [:goodbase_issues, :browser_enabled],
        env: "ISSUES_BROWSER_ENABLED"
      },
      %Setting{
        key: "issues:cloud_enabled",
        label: "Forward errors to GoodIssues Cloud",
        description:
          "Send captured errors to GoodIssues Cloud when API credentials are configured.",
        type: :boolean,
        default: true,
        config: [:goodbase_issues, :cloud_enabled],
        env: "ISSUES_CLOUD_ENABLED",
        on_change: &GoodBase.Issues.Supervisor.sync/0
      },
      %Setting{
        key: "issues:retention_days",
        label: "Retention (days)",
        description: "Local error occurrences older than this are deleted.",
        type: :integer,
        default: 30,
        config: [:goodbase_issues, :retention_days],
        env: "ISSUES_RETENTION_DAYS",
        min: 1,
        max: 3650
      }
    ]
  end
end
