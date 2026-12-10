defmodule GoodBase.Issues.SystemMonitor.Config do
  @moduledoc """
  Reads and validates `:goodbase_issues, :system_monitor` configuration.

  Disabled by default. Supports six BEAM-native metrics and four OS-level
  metrics collected via `:os_mon`.
  """

  require Logger

  @metric_keys [
    :memory_total_mb,
    :memory_processes_mb,
    :process_count,
    :atom_count,
    :port_count,
    :run_queue_length,
    :cpu_percent,
    :disk_percent,
    :system_memory_percent,
    :swap_percent
  ]

  @os_mon_metrics [:cpu_percent, :disk_percent, :system_memory_percent, :swap_percent]
  @valid_severities ["info", "warning", "critical"]

  @defaults [
    enabled: false,
    poll_interval_ms: 30_000,
    severity: "warning",
    reopen_window_hours: 24
  ]

  @min_poll_interval_ms 10_000
  @initial_delay_ms 5_000
  @max_reopen_window_hours 8_760

  @type t :: %{
          enabled: boolean(),
          poll_interval_ms: pos_integer(),
          severity: String.t(),
          reopen_window_hours: pos_integer(),
          initial_delay_ms: pos_integer(),
          metrics: %{atom() => number() | nil}
        }

  @doc "Reads `:system_monitor` configuration from the application environment."
  @spec read() :: t()
  def read do
    raw = Application.get_env(:goodbase_issues, :system_monitor, [])

    poll_interval =
      raw
      |> Keyword.get(:poll_interval_ms, @defaults[:poll_interval_ms])
      |> max(@min_poll_interval_ms)

    severity = validate_severity(Keyword.get(raw, :severity, @defaults[:severity]))

    reopen_window_hours =
      raw
      |> Keyword.get(:reopen_window_hours, @defaults[:reopen_window_hours])
      |> max(1)
      |> min(@max_reopen_window_hours)

    metrics =
      Map.new(@metric_keys, fn key ->
        raw |> Keyword.get(key) |> validate_threshold(key)
      end)

    %{
      enabled: Keyword.get(raw, :enabled, @defaults[:enabled]) == true,
      poll_interval_ms: poll_interval,
      severity: severity,
      reopen_window_hours: reopen_window_hours,
      initial_delay_ms: @initial_delay_ms,
      metrics: metrics
    }
  end

  @doc "Returns metric `{key, threshold}` pairs that have non-nil thresholds, sorted by key."
  @spec enabled_metrics(t()) :: [{atom(), number()}]
  def enabled_metrics(%{metrics: metrics}) do
    metrics
    |> Enum.filter(fn {_key, val} -> val != nil end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  @doc "Returns `true` if any OS-level metric requiring `:os_mon` is configured."
  @spec needs_os_mon?(t()) :: boolean()
  def needs_os_mon?(%{metrics: metrics}) do
    Enum.any?(@os_mon_metrics, fn key -> metrics[key] != nil end)
  end

  @doc "Returns the list of OS-level metric keys."
  @spec os_mon_metrics() :: [atom()]
  def os_mon_metrics, do: @os_mon_metrics

  defp validate_severity(severity) when severity in @valid_severities, do: severity

  defp validate_severity(invalid) do
    Logger.warning(
      "GoodBase.Issues.SystemMonitor: Invalid severity #{inspect(invalid)}, using \"warning\""
    )

    "warning"
  end

  defp validate_threshold(nil, key), do: {key, nil}

  defp validate_threshold(value, key) when is_number(value) and value > 0, do: {key, value}

  defp validate_threshold(value, key) do
    Logger.warning(
      "GoodBase.Issues.SystemMonitor: Invalid threshold for #{key}: #{inspect(value)}, ignoring"
    )

    {key, nil}
  end
end
