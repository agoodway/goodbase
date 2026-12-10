defmodule GoodBase.Issues.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    GoodBaseWeb.Telemetry.register_metrics(GoodBase.Issues.Metrics)
    GoodBase.Issues.Supervisor.start_link([])
  end
end
