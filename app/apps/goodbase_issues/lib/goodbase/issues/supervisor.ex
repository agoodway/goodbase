defmodule GoodBase.Issues.Supervisor do
  @moduledoc """
  Supervises the background processes for `GoodBase.Issues`:

    * `GoodBase.Issues.TaskSupervisor` and `GoodBase.Issues.CloudForwarder`
    * `GoodBase.Issues.LocalWriter` when local storage is enabled, plus
      `GoodBase.Issues.Retention` on `goodbase_issues:retention` nodes
    * `GoodBase.Issues.TelemetryCapture` (and its Erlang `:logger` handler)
      when either local storage or GoodIssues Cloud forwarding is active
    * OpenTelemetry auto-instrumentation (`GoodBase.Issues.Otel.Setup`) when
      `:otel` is enabled with a `:service_name`
    * Optional cloud-reporting monitors (`SystemMonitor`, `NetworkScanner`,
      `HeartbeatMonitor.Watcher`, and `CloudIPBlocker`) when individually
      enabled and GoodIssues Cloud credentials are configured. Only
      `goodbase_issues:cloud_ip_blocker` nodes participate in leader election.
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

  alias GoodBase.Workloads

  @doc "Starts the issues supervisor."
  @spec start_link(keyword() | map()) :: Supervisor.on_start()
  def start_link(opts \\ [])
  def start_link(context) when is_map(context), do: start_link([])

  def start_link(opts) do
    Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Reconciles `LocalWriter`, `Retention`, `TelemetryCapture`, and optional cloud
  monitors (`SystemMonitor`, `NetworkScanner`, `HeartbeatMonitor.Watcher`,
  `CloudIPBlocker`) under this supervisor to match current `GoodBase.Settings`
  values.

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
        sync_child(sup, Retention, local? and Workloads.enabled?(:goodbase_issues, :retention))
        sync_child(sup, TelemetryCapture, local? or cloud?)
        sync_cloud_monitors(sup, cloud?)
    end
  end

  defp sync_cloud_monitors(sup, cloud?) do
    monitor_config = SystemMonitor.Config.read()
    scanner_config = NetworkScanner.Config.read()
    cloud_ip_config = CloudIPBlocker.Config.read()
    heartbeat_configs = HeartbeatMonitor.Config.read()

    sync_child(sup, {SystemMonitor, []}, cloud? and monitor_config.enabled)
    sync_child(sup, {NetworkScanner, []}, cloud? and scanner_config.enabled)
    sync_cloud_ip_blocker(sup, cloud_ip_config, cloud?)
    sync_heartbeats(sup, heartbeat_configs, cloud?)
  end

  defp sync_cloud_ip_blocker(sup, %{enabled: true} = config, true) do
    case cloud_ip_blocker_children(config, true) do
      [spec] -> sync_child(sup, spec, true)
      [] -> sync_child(sup, CloudIPBlocker, false)
    end
  end

  defp sync_cloud_ip_blocker(sup, _config, _cloud?) do
    sync_child(sup, CloudIPBlocker, false)
  end

  defp sync_heartbeats(sup, configs, true) do
    desired_ids = MapSet.new(configs, &{:heartbeat_watcher, &1.name})

    for {{:heartbeat_watcher, _name} = id, _pid, _type, _mods} <- Supervisor.which_children(sup),
        not MapSet.member?(desired_ids, id) do
      stop_child(sup, id)
    end

    for spec <- heartbeat_monitor_children(configs, true) do
      start_child_spec(sup, spec)
    end

    :ok
  end

  defp sync_heartbeats(sup, _configs, false) do
    for {{:heartbeat_watcher, _name} = id, _pid, _type, _mods} <- Supervisor.which_children(sup) do
      stop_child(sup, id)
    end

    :ok
  end

  defp sync_child(sup, child_spec, true), do: start_child_spec(sup, child_spec)
  defp sync_child(sup, child_spec, false), do: stop_child(sup, child_id(child_spec))

  defp start_child_spec(sup, child_spec) do
    case Supervisor.start_child(sup, child_spec) do
      {:error, :already_present} ->
        _ = Supervisor.restart_child(sup, child_id(child_spec))
        :ok

      _other ->
        :ok
    end
  end

  defp stop_child(sup, id) do
    _ = Supervisor.terminate_child(sup, id)
    _ = Supervisor.delete_child(sup, id)
    :ok
  end

  defp child_id(%{id: id}), do: id
  defp child_id({mod, _opts}) when is_atom(mod), do: mod
  defp child_id(mod) when is_atom(mod), do: mod

  @impl true
  def init(_opts) do
    GoodBaseWeb.Telemetry.register_metrics(GoodBase.Issues.Metrics)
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

  defp local_children(true),
    do: [LocalWriter | Workloads.children(:goodbase_issues, :retention, [Retention])]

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

    if Workloads.enabled?(:goodbase_issues, :cloud_ip_blocker) do
      [{CloudIPBlocker, opts}]
    else
      GenServer.cast({:global, CloudIPBlocker}, {:sync_node, node()})
      []
    end
  end

  defp cloud_ip_blocker_children(_config, _cloud?) do
    CloudIPBlocker.Store.clear()
    []
  end
end
