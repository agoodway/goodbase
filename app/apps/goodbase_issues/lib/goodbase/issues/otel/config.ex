defmodule GoodBase.Issues.Otel.Config do
  @moduledoc """
  Reads OpenTelemetry auto-instrumentation configuration from `:goodbase_issues, :otel`.

  Disabled by default. Requires both `enabled: true` and a non-empty
  `:service_name` as an explicit gate before attaching instrumentation; the host
  application configures the `:opentelemetry` SDK resource and exporter in
  `config/runtime.exs`. Defaults `:ecto_repo_prefix` to `[:goodbase, :repo]` so
  GoodBase's primary repo is instrumented out of the box when OTel is enabled;
  set `ecto_repo_prefix: nil` to opt out.
  """

  require Logger

  @defaults %{
    enabled: false,
    service_name: nil,
    ecto_repo_prefix: [:goodbase, :repo],
    phoenix: true,
    liveview: true
  }

  @type t :: %{
          enabled: boolean(),
          service_name: String.t() | nil,
          ecto_repo_prefix: [atom()] | nil | false,
          phoenix: boolean(),
          liveview: boolean()
        }

  @doc "Reads `:otel` configuration merged over defaults."
  @spec read() :: t()
  def read do
    config = Application.get_env(:goodbase_issues, :otel, [])

    if Keyword.keyword?(config) do
      Map.merge(@defaults, Map.new(config))
    else
      Logger.warning(
        "GoodBase.Issues.Otel: Invalid :otel config (expected keyword list, got #{inspect(config)}), using defaults"
      )

      @defaults
    end
  end

  @doc "Returns `true` when OpenTelemetry auto-instrumentation is enabled with a non-empty `:service_name`."
  @spec enabled?(map()) :: boolean()
  def enabled?(%{enabled: true, service_name: name}) when is_binary(name),
    do: String.trim(name) != ""

  def enabled?(_config), do: false
end
