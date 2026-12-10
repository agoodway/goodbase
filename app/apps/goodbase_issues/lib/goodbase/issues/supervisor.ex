defmodule GoodBase.Issues.Supervisor do
  @moduledoc """
  Supervises the background processes for `GoodBase.Issues`:

    * `GoodBase.Issues.TaskSupervisor` and `GoodBase.Issues.CloudForwarder`
    * `GoodBase.Issues.LocalWriter` and `GoodBase.Issues.Retention` when local
      storage is enabled
    * `GoodBase.Issues.TelemetryCapture` (and its Erlang `:logger` handler)
      when either local storage or GoodIssues Cloud forwarding is active
    * OpenTelemetry auto-instrumentation (`GoodBase.Issues.Otel.Setup`) when
      `:otel` is enabled with a `:service_name`
    * Optional cloud-reporting monitors (`SystemMonitor`, `NetworkScanner`,
      `HeartbeatMonitor.Watcher`, and `CloudIPBlocker`) when individually
      enabled and GoodIssues Cloud credentials are configured
  """
  use Supervisor

  alias GoodBase.Issues.{
    CloudForwarder,
    CloudIPBlocker,
    Config,
    HeartbeatMonitor,
    LocalWriter,
    NetworkScanner,
    Otel,
    Retention,
    SystemMonitor,
    TelemetryCapture
  }

  @doc "Starts the issues supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Reconciles `LocalWriter`, `Retention`, and `TelemetryCapture` under this
  supervisor to match the current `GoodBase.Settings` values.

  Called by `GoodBase.Settings.Cache` when `issues:local_enabled` or
  `issues:cloud_enabled` changes live at `/admin/settings`.
  """
  @spec sync() :: :ok
  def sync do
    case Process.whereis(__MODULE__) do
      nil ->
        :ok

      sup ->
        local? = Config.local_enabled?()
        cloud? = Config.cloud_configured?()

        sync_child(sup, LocalWriter, local?)
        sync_child(sup, Retention, local?)
        sync_child(sup, TelemetryCapture, local? or cloud?)
    end
  end

  defp sync_child(sup, child_mod, true) do
    case Supervisor.start_child(sup, child_mod) do
      {:error, :already_present} ->
        _ = Supervisor.restart_child(sup, child_mod)
        :ok

      _other ->
        :ok
    end
  end

  defp sync_child(sup, child_mod, false) do
    _ = Supervisor.terminate_child(sup, child_mod)
    _ = Supervisor.delete_child(sup, child_mod)
    :ok
  end

  @impl true
  def init(_opts) do
    local? = Config.local_enabled?()
    cloud? = Config.cloud_configured?()
    otel_config = Otel.Config.read()
    monitor_config = SystemMonitor.Config.read()
    heartbeat_configs = HeartbeatMonitor.Config.read()
    scanner_config = NetworkScanner.Config.read()
    cloud_ip_config = CloudIPBlocker.Config.read()

    children =
      [
        {Task.Supervisor, name: GoodBase.Issues.TaskSupervisor},
        CloudForwarder
      ] ++
        local_children(local?) ++
        capture_children(local? or cloud?) ++
        otel_children(otel_config) ++
        system_monitor_children(monitor_config, cloud?) ++
        heartbeat_monitor_children(heartbeat_configs, cloud?) ++
        network_scanner_children(scanner_config, cloud?) ++
        cloud_ip_blocker_children(cloud_ip_config, cloud?)

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp local_children(true), do: [LocalWriter, Retention]
  defp local_children(false), do: []

  defp capture_children(true), do: [TelemetryCapture]
  defp capture_children(false), do: []

  defp otel_children(otel_config) do
    if Otel.Config.enabled?(otel_config) do
      [{Task, fn -> Otel.Setup.setup_auto_instrumentation(otel_config) end}]
    else
      []
    end
  end

  defp system_monitor_children(%{enabled: true}, true), do: [{SystemMonitor, []}]
  defp system_monitor_children(_config, _cloud?), do: []

  defp heartbeat_monitor_children(configs, true) when configs != [] do
    Enum.map(configs, fn config ->
      Supervisor.child_spec(
        {HeartbeatMonitor.Watcher, config},
        id: {:heartbeat_watcher, config.name}
      )
    end)
  end

  defp heartbeat_monitor_children(_configs, _cloud?), do: []

  defp network_scanner_children(%{enabled: true}, true), do: [{NetworkScanner, []}]
  defp network_scanner_children(_config, _cloud?), do: []

  defp cloud_ip_blocker_children(%{enabled: true} = config, true) do
    opts = [
      enabled: true,
      fetch_interval_ms: config.fetch_interval_ms,
      retry_base_ms: config.retry_base_ms,
      retry_max_ms: config.retry_max_ms
    ]

    [{CloudIPBlocker, opts}]
  end

  defp cloud_ip_blocker_children(_config, _cloud?) do
    CloudIPBlocker.Store.clear()
    []
  end
end
