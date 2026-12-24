defmodule GoodBase.Issues.NetworkScanner.Config do
  @moduledoc """
  Reads and validates `:goodbase_issues, :network_scanner` configuration.

  Disabled by default. Supports `:deny` (configured ports must not be open) and
  `:allow` (only configured ports may be open among well-known service ports).
  """

  require Logger

  @valid_severities ["info", "warning", "critical"]
  @valid_strategies [:deny, :allow]
  @loopback_addresses ["127.0.0.1", "::1", "localhost"]
  @default_deny_ports [3306, 5432, 6379, 11_211, 9200, 27_017]

  @well_known_ports [
    20,
    21,
    22,
    23,
    25,
    53,
    67,
    68,
    69,
    80,
    110,
    111,
    119,
    123,
    135,
    137,
    138,
    139,
    143,
    161,
    162,
    179,
    389,
    443,
    445,
    465,
    514,
    515,
    587,
    631,
    636,
    873,
    993,
    995,
    1080,
    1433,
    1434,
    1521,
    1723,
    2049,
    2181,
    3000,
    3306,
    3389,
    4000,
    4369,
    5000,
    5432,
    5672,
    5900,
    5984,
    6379,
    6443,
    7001,
    7002,
    8000,
    8080,
    8443,
    8888,
    9042,
    9090,
    9200,
    9300,
    9418,
    10_000,
    11_211,
    15_672,
    25_565,
    27_017,
    27_018,
    28_015,
    50_000
  ]

  @defaults [
    enabled: false,
    scan_interval_ms: 3_600_000,
    host: "127.0.0.1",
    strategy: :deny,
    ports: @default_deny_ports,
    connect_timeout_ms: 1_000,
    severity: "warning",
    source: "network_scanner",
    reopen_window_hours: 24
  ]

  @min_scan_interval_ms 60_000
  @min_connect_timeout_ms 100
  @max_connect_timeout_ms 5_000
  @max_reopen_window_hours 8_760
  @max_source_length 64

  @type t :: %{
          enabled: boolean(),
          scan_interval_ms: pos_integer(),
          host: String.t(),
          strategy: :deny | :allow,
          ports: [pos_integer()],
          connect_timeout_ms: pos_integer(),
          severity: String.t(),
          source: String.t(),
          reopen_window_hours: pos_integer()
        }

  @doc "Reads `:network_scanner` configuration from the application environment."
  @spec read() :: t()
  def read do
    raw = Application.get_env(:goodbase_issues, :network_scanner, [])

    scan_interval =
      raw
      |> Keyword.get(:scan_interval_ms, @defaults[:scan_interval_ms])
      |> max(@min_scan_interval_ms)

    connect_timeout =
      raw
      |> Keyword.get(:connect_timeout_ms, @defaults[:connect_timeout_ms])
      |> max(@min_connect_timeout_ms)
      |> min(@max_connect_timeout_ms)

    reopen_window =
      raw
      |> Keyword.get(:reopen_window_hours, @defaults[:reopen_window_hours])
      |> max(1)
      |> min(@max_reopen_window_hours)

    %{
      enabled: Keyword.get(raw, :enabled, @defaults[:enabled]) == true,
      scan_interval_ms: scan_interval,
      host: validate_host(Keyword.get(raw, :host, @defaults[:host])),
      strategy: validate_strategy(Keyword.get(raw, :strategy, @defaults[:strategy])),
      ports: validate_ports(Keyword.get(raw, :ports, @defaults[:ports])),
      connect_timeout_ms: connect_timeout,
      severity: validate_severity(Keyword.get(raw, :severity, @defaults[:severity])),
      source: validate_source(Keyword.get(raw, :source, @defaults[:source])),
      reopen_window_hours: reopen_window
    }
  end

  @doc """
  Returns the sorted unique list of ports to scan for `config`.

  An optional `:scan_ports` key overrides strategy-based selection (for testing).
  """
  @spec scan_ports(map()) :: [pos_integer()]
  def scan_ports(%{scan_ports: ports}) when is_list(ports),
    do: ports |> Enum.uniq() |> Enum.sort()

  def scan_ports(%{strategy: :deny, ports: ports}),
    do: ports |> Enum.uniq() |> Enum.sort()

  def scan_ports(%{strategy: :allow}), do: @well_known_ports

  @doc "Returns the well-known service ports scanned in `:allow` mode."
  @spec well_known_ports() :: [pos_integer()]
  def well_known_ports, do: @well_known_ports

  defp validate_strategy(strategy) when strategy in @valid_strategies, do: strategy

  defp validate_strategy(invalid) do
    Logger.warning(
      "GoodBase.Issues.NetworkScanner: Invalid strategy #{inspect(invalid)}, using :deny"
    )

    :deny
  end

  defp validate_severity(severity) when severity in @valid_severities, do: severity

  defp validate_severity(invalid) do
    Logger.warning(
      "GoodBase.Issues.NetworkScanner: Invalid severity #{inspect(invalid)}, using \"warning\""
    )

    "warning"
  end

  defp validate_host(host) when host in @loopback_addresses, do: host

  defp validate_host(host) when is_binary(host) do
    Logger.warning(
      "GoodBase.Issues.NetworkScanner: Non-loopback host #{inspect(host)} configured — scanning remote hosts is discouraged"
    )

    host
  end

  defp validate_host(_invalid), do: @defaults[:host]

  defp validate_ports(ports) when is_list(ports) do
    {valid, invalid} =
      Enum.split_with(ports, fn port -> is_integer(port) and port >= 1 and port <= 65_535 end)

    if invalid != [] do
      Logger.warning(
        "GoodBase.Issues.NetworkScanner: Invalid port numbers ignored: #{inspect(invalid)}"
      )
    end

    valid
  end

  defp validate_ports(_other), do: @defaults[:ports]

  defp validate_source(source) when is_binary(source) do
    if String.length(source) > @max_source_length do
      Logger.warning(
        "GoodBase.Issues.NetworkScanner: Source too long, truncating to #{@max_source_length} chars"
      )

      String.slice(source, 0, @max_source_length)
    else
      source
    end
  end

  defp validate_source(_invalid), do: @defaults[:source]
end
