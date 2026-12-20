defmodule GoodBase.Issues.Workloads do
  @moduledoc """
  Selects shared database retention and eligibility to lead cloud IP snapshot
  distribution. Reporting, IP lookups, VM metrics, listener checks and heartbeat
  checks stay on each node because their targets can be local.
  """
  @behaviour GoodBase.Workloads.Source

  @impl true
  def workloads, do: [goodbase_issues: :retention, goodbase_issues: :cloud_ip_blocker]
end
