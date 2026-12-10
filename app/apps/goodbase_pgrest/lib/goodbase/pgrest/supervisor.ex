defmodule GoodBase.PgRest.Supervisor do
  @moduledoc """
  Supervises `PgRest.Registry` and the cached runtime configuration lifecycle
  when `:goodbase_pgrest` is enabled.

  When `config :goodbase_pgrest, enabled: false` (the default), starts an empty
  supervisor and registers no telemetry, debug log handlers, or `:persistent_term`
  entries.
  """

  use Supervisor

  alias GoodBase.PgRest.{Config, Metrics, Policy, RuntimeGuard}
  alias GoodBase.PgRest.DebugLog.Handler, as: DebugLogHandler

  @doc "Starts the PgRest supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(_opts) do
    children =
      if Config.enabled?() do
        Config.validate!()
        Policy.validate!()

        GoodBase.DebugLog.register(handlers: [DebugLogHandler])
        GoodBaseWeb.Telemetry.register_metrics(Metrics)

        [
          RuntimeGuard,
          {PgRest.Registry, Config.registry_opts()}
        ]
      else
        []
      end

    Supervisor.init(children, strategy: :one_for_one)
  end
end
