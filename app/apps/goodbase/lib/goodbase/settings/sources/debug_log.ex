defmodule GoodBase.Settings.Sources.DebugLog do
  @moduledoc "Whether the debug log captures events, and how long it keeps them."
  @behaviour GoodBase.Settings.Source

  alias GoodBase.Settings.Setting

  @impl true
  def key, do: "debug_log"

  @impl true
  def name, do: "Debug log"

  @impl true
  def description, do: "Telemetry event capture and retention window for /admin/debug-log."

  @impl true
  def settings do
    [
      %Setting{
        key: "debug_log:enabled",
        label: "Capture events",
        description: "Store registered telemetry events at /admin/debug-log.",
        type: :boolean,
        default: true,
        config: [:goodbase, GoodBase.DebugLog, :enabled],
        env: "DEBUG_LOG_ENABLED",
        on_change: &GoodBase.DebugLog.Supervisor.sync/0
      },
      %Setting{
        key: "debug_log:retention_days",
        label: "Retention (days)",
        description: "Entries older than this are deleted.",
        type: :integer,
        default: 30,
        config: [:goodbase, GoodBase.DebugLog, :retention_days],
        env: "DEBUG_LOG_RETENTION_DAYS",
        min: 1,
        max: 3650
      }
    ]
  end
end
