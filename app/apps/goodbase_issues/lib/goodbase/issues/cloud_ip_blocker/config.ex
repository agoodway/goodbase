defmodule GoodBase.Issues.CloudIPBlocker.Config do
  @moduledoc """
  Reads and validates `:goodbase_issues, :cloud_ip_blocker` configuration.

  Disabled by default.
  """

  @defaults [
    enabled: false,
    fetch_interval_ms: 21_600_000,
    retry_base_ms: 30_000,
    retry_max_ms: 900_000
  ]

  @min_fetch_interval_ms 60_000
  @min_retry_base_ms 1_000
  @min_retry_max_ms 60_000

  @type t :: %{
          enabled: boolean(),
          fetch_interval_ms: pos_integer(),
          retry_base_ms: pos_integer(),
          retry_max_ms: pos_integer()
        }

  @doc "Reads `:cloud_ip_blocker` configuration from the application environment."
  @spec read() :: t()
  def read do
    raw = Application.get_env(:goodbase_issues, :cloud_ip_blocker, [])

    fetch_interval =
      raw
      |> Keyword.get(:fetch_interval_ms, @defaults[:fetch_interval_ms])
      |> max(@min_fetch_interval_ms)

    retry_base =
      raw
      |> Keyword.get(:retry_base_ms, @defaults[:retry_base_ms])
      |> max(@min_retry_base_ms)

    retry_max =
      raw
      |> Keyword.get(:retry_max_ms, @defaults[:retry_max_ms])
      |> max(@min_retry_max_ms)

    %{
      enabled: Keyword.get(raw, :enabled, @defaults[:enabled]) == true,
      fetch_interval_ms: fetch_interval,
      retry_base_ms: retry_base,
      retry_max_ms: retry_max
    }
  end
end
