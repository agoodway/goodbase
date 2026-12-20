defmodule GoodBase.Issues.Metrics do
  @moduledoc """
  `Telemetry.Metrics` definitions for `GoodBase.Issues`, registered with
  `GoodBaseWeb.Telemetry` on application start so LiveDashboard and any user
  metrics reporter observe error capture drops, failures, mutes, and pruning.
  """

  import Telemetry.Metrics

  @doc "Returns the `Telemetry.Metrics` definitions emitted by `apps/goodbase_issues`."
  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    [
      counter("goodbase_issues.local.dropped.count", tags: [:reason, :source]),
      counter("goodbase_issues.local.write_failed.count", tags: [:reason, :source]),
      counter("goodbase_issues.cloud.dropped.count", tags: [:reason, :source]),
      counter("goodbase_issues.cloud.failed.count", tags: [:source]),
      counter("goodbase_issues.cloud.muted.count", tags: [:source]),
      sum("goodbase_issues.retention.deleted_occurrences"),
      sum("goodbase_issues.retention.deleted_errors")
    ]
  end
end
