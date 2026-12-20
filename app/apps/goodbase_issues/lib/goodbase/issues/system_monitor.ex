defmodule GoodBase.Issues.SystemMonitor do
  @moduledoc """
  Monitors BEAM and `:os_mon` resource metrics and reports threshold breaches as
  incidents to GoodIssues Cloud, auto-resolving them when metrics recover.

  Disabled by default. Configure under `:goodbase_issues, :system_monitor` and
  provide GoodIssues Cloud credentials to enable.
  """

  use GenServer

  require Logger

  alias GoodBase.Issues.Config, as: IssuesConfig
  alias GoodBase.Issues.IncidentReporter
  alias GoodBase.Issues.SystemMonitor.{Collectors, Config}

  @metric_info %{
    memory_total_mb: %{
      unit: "megabytes",
      fingerprint: "system_memory_total_threshold",
      label: "Total BEAM memory"
    },
    memory_processes_mb: %{
      unit: "megabytes",
      fingerprint: "system_memory_processes_threshold",
      label: "Process memory"
    },
    process_count: %{
      unit: "count",
      fingerprint: "system_process_count_threshold",
      label: "Process count"
    },
    atom_count: %{unit: "count", fingerprint: "system_atom_count_threshold", label: "Atom count"},
    port_count: %{unit: "count", fingerprint: "system_port_count_threshold", label: "Port count"},
    run_queue_length: %{
      unit: "count",
      fingerprint: "system_run_queue_length_threshold",
      label: "Run queue length"
    },
    cpu_percent: %{unit: "percent", fingerprint: "system_cpu_threshold", label: "CPU utilization"},
    disk_percent: %{unit: "percent", fingerprint: "system_disk_threshold", label: "Disk usage"},
    system_memory_percent: %{
      unit: "percent",
      fingerprint: "system_memory_percent_threshold",
      label: "System memory"
    },
    swap_percent: %{
      unit: "percent",
      fingerprint: "system_swap_percent_threshold",
      label: "Swap usage"
    }
  }

  @type t :: %__MODULE__{}

  defstruct [
    :config,
    :cloud_config,
    :active_metrics,
    :pending_metrics,
    :hostname,
    active_incidents: %{}
  ]

  @doc "Starts the system monitor GenServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  @spec init(keyword()) :: {:ok, t()} | :ignore
  def init(opts) do
    config = Keyword.get_lazy(opts, :monitor_config, &Config.read/0)
    hostname_fun = Keyword.get(opts, :hostname_fun, &:inet.gethostname/0)

    case IssuesConfig.cloud_config() do
      {:ok, cloud_config} ->
        init_with_config(config, cloud_config, hostname_fun)

      :disabled ->
        Logger.info("GoodBase.Issues.SystemMonitor: Cloud reporting disabled, skipping start")
        :ignore
    end
  end

  defp init_with_config(config, cloud_config, hostname_fun) do
    if Config.needs_os_mon?(config) do
      ensure_os_mon_started()
    end

    {active_metrics, pending_metrics} = resolve_metrics(config)

    if active_metrics == [] and pending_metrics == [] do
      Logger.info("GoodBase.Issues.SystemMonitor: No metrics configured, skipping start")
      :ignore
    else
      hostname = IncidentReporter.resolve_hostname(hostname_fun)

      Logger.info(
        "GoodBase.Issues.SystemMonitor: Monitoring #{length(active_metrics)} metrics, polling every #{config.poll_interval_ms}ms"
      )

      Process.send_after(self(), :poll, config.initial_delay_ms)

      {:ok,
       %__MODULE__{
         config: config,
         cloud_config: cloud_config,
         active_metrics: active_metrics,
         pending_metrics: pending_metrics,
         hostname: hostname,
         active_incidents: %{}
       }}
    end
  end

  defp ensure_os_mon_started do
    case Application.ensure_all_started(:os_mon) do
      {:ok, _apps} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "GoodBase.Issues.SystemMonitor: Failed to start :os_mon: #{inspect(reason)}"
        )
    end
  end

  @impl true
  def handle_call(:health, _from, state) do
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:poll, state) do
    new_state =
      if IssuesConfig.cloud_enabled?() do
        {promoted, memsup_data} = maybe_promote_pending(state)
        %{promoted | active_incidents: poll_metrics(promoted, memsup_data)}
      else
        state
      end

    Process.send_after(self(), :poll, new_state.config.poll_interval_ms)
    {:noreply, new_state}
  end

  @impl true
  def handle_info({:incident_result, key, result}, state) do
    active =
      IncidentReporter.apply_incident_result(
        state.active_incidents,
        key,
        result,
        "GoodBase.Issues.SystemMonitor"
      )

    {:noreply, %{state | active_incidents: active}}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    {:noreply, state}
  end

  defp resolve_metrics(config) do
    {active, pending} =
      config
      |> Config.enabled_metrics()
      |> Enum.split_with(fn {key, _threshold} -> Collectors.available?(key) end)

    for {key, _threshold} <- pending do
      Logger.warning(
        "GoodBase.Issues.SystemMonitor: #{key} collector unavailable on this platform, will retry"
      )
    end

    {active, pending}
  end

  defp maybe_promote_pending(%{pending_metrics: []} = state), do: {state, nil}

  defp maybe_promote_pending(state) do
    {newly_active, still_pending} =
      Enum.split_with(state.pending_metrics, fn {key, _threshold} ->
        Collectors.available?(key)
      end)

    for {key, _threshold} <- newly_active do
      Logger.info("GoodBase.Issues.SystemMonitor: #{key} collector now available, activating")
    end

    active_metrics = state.active_metrics ++ newly_active
    memsup_data = maybe_prefetch_memsup(active_metrics)

    {%{state | active_metrics: active_metrics, pending_metrics: still_pending}, memsup_data}
  end

  defp maybe_prefetch_memsup(active_metrics) do
    has_memsup =
      Enum.any?(active_metrics, fn {key, _threshold} ->
        key in [:system_memory_percent, :swap_percent]
      end)

    if has_memsup do
      case Collectors.collect_memsup() do
        {:ok, data} -> data
        :error -> nil
      end
    end
  end

  defp poll_metrics(state, memsup_data) do
    memsup_data = memsup_data || maybe_prefetch_memsup(state.active_metrics)

    Enum.reduce(state.active_metrics, state.active_incidents, fn {metric_key, threshold}, acc ->
      case collect_metric(metric_key, memsup_data) do
        {:ok, value} when metric_key == :disk_percent ->
          handle_disk_metrics(value, threshold, acc, state)

        {:ok, value} ->
          handle_single_metric(metric_key, value, threshold, acc, state)

        :error ->
          acc
      end
    end)
  end

  defp collect_metric(:system_memory_percent, %{system_memory_percent: val}), do: {:ok, val}
  defp collect_metric(:swap_percent, %{swap_percent: val}), do: {:ok, val}
  defp collect_metric(key, _memsup_data), do: Collectors.collect(key)

  defp handle_disk_metrics(partitions, threshold, active_incidents, state) do
    Enum.reduce(partitions, active_incidents, fn {partition_id, percent}, acc ->
      incident_key = {:disk_percent, partition_id}

      if percent > threshold do
        fingerprint =
          "system_disk_threshold_#{sanitize_fingerprint(partition_id)}_#{state.hostname}"

        title =
          "Disk usage on #{partition_id} exceeded threshold: #{Float.round(percent, 1)}% (threshold: #{threshold}%)"

        create_incident(acc, incident_key, state, %{
          fingerprint: fingerprint,
          title: title,
          metric: "disk_percent",
          current_value: percent,
          threshold: threshold,
          unit: "percent"
        })
      else
        maybe_resolve_incident(acc, incident_key, state)
      end
    end)
  end

  defp handle_single_metric(metric_key, value, threshold, active_incidents, state) do
    if value > threshold do
      %{unit: unit, fingerprint: base_fingerprint} = Map.fetch!(@metric_info, metric_key)
      fingerprint = "#{base_fingerprint}_#{state.hostname}"
      title = format_reason(metric_key, value, threshold, unit)

      create_incident(active_incidents, metric_key, state, %{
        fingerprint: fingerprint,
        title: title,
        metric: to_string(metric_key),
        current_value: value,
        threshold: threshold,
        unit: unit
      })
    else
      maybe_resolve_incident(active_incidents, metric_key, state)
    end
  end

  defp create_incident(active_incidents, key, state, incident) do
    if Map.has_key?(active_incidents, key) do
      active_incidents
    else
      do_create_incident(active_incidents, key, state, incident)
    end
  end

  defp do_create_incident(active_incidents, key, state, incident) do
    payload = %{
      project_id: state.cloud_config.project_id,
      fingerprint: incident.fingerprint,
      title: incident.title,
      severity: state.config.severity,
      source: "system_monitor",
      context: %{
        metric: incident.metric,
        current_value: incident.current_value,
        threshold: incident.threshold,
        unit: incident.unit,
        node: to_string(node()),
        hostname: state.hostname
      },
      metadata: %{
        node: to_string(node()),
        hostname: state.hostname
      },
      reopen_window_hours: state.config.reopen_window_hours
    }

    opts =
      if state.cloud_config.async do
        [notify: self(), key: key]
      else
        [async: false]
      end

    case IncidentReporter.create_incident(state.cloud_config.client, payload, opts) do
      {:ok, %{data: %{id: incident_id}}} when is_binary(incident_id) ->
        Map.put(active_incidents, key, incident_id)

      _other ->
        active_incidents
    end
  end

  defp maybe_resolve_incident(active_incidents, key, state) do
    case Map.get(active_incidents, key) do
      nil ->
        active_incidents

      incident_id ->
        IncidentReporter.resolve_active_incident(
          state.cloud_config.client,
          active_incidents,
          key,
          incident_id,
          async: state.cloud_config.async,
          notify: self()
        )
    end
  end

  defp format_reason(metric_key, value, threshold, unit) do
    %{label: label} = Map.fetch!(@metric_info, metric_key)
    formatted_value = format_value(value, unit)
    formatted_threshold = format_value(threshold, unit)
    "#{label} exceeded threshold: #{formatted_value} (threshold: #{formatted_threshold})"
  end

  defp sanitize_fingerprint(value) when is_binary(value) do
    value
    |> String.replace(~r/[^a-zA-Z0-9_\-]/, "-")
    |> String.trim("-")
  end

  defp sanitize_fingerprint(value), do: sanitize_fingerprint(to_string(value))

  defp format_value(value, "percent") when is_float(value), do: "#{Float.round(value, 1)}%"
  defp format_value(value, "percent"), do: "#{value}%"
  defp format_value(value, "megabytes") when is_float(value), do: "#{Float.round(value, 1)} MB"
  defp format_value(value, "megabytes"), do: "#{value} MB"
  defp format_value(value, _unit), do: "#{value}"
end
