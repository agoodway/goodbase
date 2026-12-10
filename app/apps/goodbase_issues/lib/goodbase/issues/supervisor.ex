defmodule GoodBase.Issues.Supervisor do
  @moduledoc """
  Supervises the background processes for `GoodBase.Issues`:

    * `GoodBase.Issues.TaskSupervisor` and `GoodBase.Issues.CloudForwarder`
    * `GoodBase.Issues.LocalWriter` and `GoodBase.Issues.Retention` when local
      storage is enabled
    * `GoodBase.Issues.TelemetryCapture` (and its Erlang `:logger` handler)
      when either local storage or GoodIssues Cloud forwarding is active
  """
  use Supervisor

  alias GoodBase.Issues.{
    CloudForwarder,
    Config,
    LocalWriter,
    Retention,
    TelemetryCapture
  }

  @doc "Starts the issues supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(_opts) do
    local? = Config.local_enabled?()
    cloud? = Config.cloud_configured?()

    children =
      [
        {Task.Supervisor, name: GoodBase.Issues.TaskSupervisor},
        CloudForwarder
      ] ++
        local_children(local?) ++
        capture_children(local? or cloud?)

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp local_children(true), do: [LocalWriter, Retention]
  defp local_children(false), do: []

  defp capture_children(true), do: [TelemetryCapture]
  defp capture_children(false), do: []
end
