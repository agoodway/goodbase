defmodule GoodBase.Issues.NetworkScanner do
  @moduledoc """
  Periodically scans local TCP ports for unexpected listeners and reports
  violations as incidents to GoodIssues Cloud, auto-resolving them once closed.

  Disabled by default. Configure under `:goodbase_issues, :network_scanner` and
  provide GoodIssues Cloud credentials to enable.
  """

  use GenServer

  require Logger

  alias GoodBase.Issues.Config, as: IssuesConfig
  alias GoodBase.Issues.IncidentReporter
  alias GoodBase.Issues.NetworkScanner.Config

  @initial_delay_ms 5_000

  @type t :: %__MODULE__{}

  defstruct [:config, :cloud_config, :hostname, active_incidents: %{}]

  @doc "Starts the network scanner GenServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  @spec init(keyword()) :: {:ok, t()} | :ignore
  def init(opts) do
    config = Keyword.get_lazy(opts, :scanner_config, &Config.read/0)
    hostname_fun = Keyword.get(opts, :hostname_fun, &:inet.gethostname/0)

    case IssuesConfig.cloud_config() do
      {:ok, cloud_config} ->
        hostname = IncidentReporter.resolve_hostname(hostname_fun)

        Logger.info(
          "GoodBase.Issues.NetworkScanner: Scanning #{config.host} every #{config.scan_interval_ms}ms (strategy: #{config.strategy})"
        )

        Process.send_after(self(), :scan, @initial_delay_ms)

        {:ok,
         %__MODULE__{
           config: config,
           cloud_config: cloud_config,
           hostname: hostname,
           active_incidents: %{}
         }}

      :disabled ->
        Logger.info("GoodBase.Issues.NetworkScanner: Cloud reporting disabled, skipping start")
        :ignore
    end
  end

  @impl true
  def handle_call(:health, _from, state) do
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:scan, state) do
    new_active_incidents =
      if IssuesConfig.cloud_enabled?() do
        perform_scan(state)
      else
        state.active_incidents
      end

    Process.send_after(self(), :scan, state.config.scan_interval_ms)
    {:noreply, %{state | active_incidents: new_active_incidents}}
  end

  @impl true
  def handle_info({:incident_result, key, result}, state) do
    active =
      IncidentReporter.apply_incident_result(
        state.active_incidents,
        key,
        result,
        "GoodBase.Issues.NetworkScanner"
      )

    {:noreply, %{state | active_incidents: active}}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    {:noreply, state}
  end

  defp perform_scan(state) do
    ports_to_scan = Config.scan_ports(state.config)
    open_ports = scan_ports(ports_to_scan, state.config)
    violating_ports = find_violations(open_ports, state.config)

    active_incidents =
      Enum.reduce(violating_ports, state.active_incidents, fn port, acc ->
        create_port_incident(acc, port, state)
      end)

    resolve_cleared_incidents(violating_ports, %{state | active_incidents: active_incidents})
  end

  defp scan_ports(ports, config) do
    host = to_charlist(config.host)
    timeout = config.connect_timeout_ms

    Enum.filter(ports, fn port ->
      case :gen_tcp.connect(host, port, [], timeout) do
        {:ok, socket} ->
          :gen_tcp.close(socket)
          true

        {:error, _reason} ->
          false
      end
    end)
  end

  defp find_violations(open_ports, %{strategy: :deny, ports: deny_list}) do
    deny_set = MapSet.new(deny_list)
    Enum.filter(open_ports, &MapSet.member?(deny_set, &1))
  end

  defp find_violations(open_ports, %{strategy: :allow, ports: allow_list}) do
    allow_set = MapSet.new(allow_list)
    Enum.reject(open_ports, &MapSet.member?(allow_set, &1))
  end

  defp create_port_incident(active_incidents, port, state) do
    if Map.has_key?(active_incidents, port) do
      active_incidents
    else
      do_create_port_incident(active_incidents, port, state)
    end
  end

  defp do_create_port_incident(active_incidents, port, state) do
    payload = %{
      project_id: state.cloud_config.project_id,
      fingerprint: "network_scan_port_#{port}_#{state.hostname}",
      title: "Unexpected open port: #{port} on #{state.hostname}",
      severity: state.config.severity,
      source: state.config.source,
      context: %{
        port: port,
        host: state.config.host,
        hostname: state.hostname,
        node: to_string(node()),
        strategy: to_string(state.config.strategy),
        scanned_at: DateTime.utc_now() |> DateTime.to_iso8601()
      },
      metadata: %{
        strategy: to_string(state.config.strategy),
        port_list: state.config.ports
      },
      reopen_window_hours: state.config.reopen_window_hours
    }

    opts =
      if state.cloud_config.async do
        [notify: self(), key: port]
      else
        [async: false]
      end

    case IncidentReporter.create_incident(state.cloud_config.client, payload, opts) do
      {:ok, %{data: %{id: incident_id}}} when is_binary(incident_id) ->
        Map.put(active_incidents, port, incident_id)

      _other ->
        active_incidents
    end
  end

  defp resolve_cleared_incidents(violating_ports, state) do
    violating_set = MapSet.new(violating_ports)

    Enum.reduce(state.active_incidents, state.active_incidents, fn {port, incident_id}, acc ->
      if MapSet.member?(violating_set, port) do
        acc
      else
        IncidentReporter.resolve_active_incident(
          state.cloud_config.client,
          acc,
          port,
          incident_id,
          async: state.cloud_config.async,
          notify: self()
        )
      end
    end)
  end
end
