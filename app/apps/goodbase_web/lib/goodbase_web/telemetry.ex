defmodule GoodBaseWeb.Telemetry do
  @moduledoc """
  The application's metrics list and the poller for periodic VM measurements.

  Upstream defines metrics for Phoenix, the Repo, the VM and the debug log.
  A user app adds its own from its `Application.start/2`:

      GoodBaseWeb.Telemetry.register_metrics(MyApp.Metrics)

  where `MyApp.Metrics` exports `metrics/0`, a list of `Telemetry.Metrics`
  definitions. LiveDashboard reads `metrics/0` when its page renders, so
  registered metrics appear there with no further wiring.

  Upstream starts no reporter. A user app that wants one starts it in its
  own supervision tree, after registering, with
  `metrics: GoodBaseWeb.Telemetry.metrics()`.

  `config :goodbase_web, GoodBaseWeb.Telemetry, enabled: false` (or
  `TELEMETRY_ENABLED=false`) starts no poller and empties `metrics/0`. Code
  still emits `:telemetry` events, which cost almost nothing unobserved.
  """
  use Supervisor
  import Telemetry.Metrics

  @registered {__MODULE__, :registered_metrics}

  @doc "Starts the supervisor."
  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    children =
      if enabled?() do
        [
          # Telemetry poller will execute the given period measurements
          # every 10_000ms. Learn more here: https://telemetry-metrics.hexdocs.pm
          {:telemetry_poller,
           measurements: [{__MODULE__, :run_periodic_measurements, []}], period: 10_000}
        ]
      else
        []
      end

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc """
  Whether metrics are on: the `:enabled` key of
  `config :goodbase_web, GoodBaseWeb.Telemetry`, true unless set to false.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    :goodbase_web |> Application.get_env(__MODULE__, []) |> Keyword.get(:enabled, true) != false
  end

  @doc """
  Adds a module's metrics to `metrics/0`. Call it at application or plugin start.

  The module must export `metrics/0` returning a list of `Telemetry.Metrics`
  definitions; otherwise this raises `ArgumentError`. Pass an optional `owner`
  tag so `unregister_metrics/1` can cleanly remove all metrics registered by that
  owner on shutdown or failed init. Registering the same pair twice is a no-op.
  """
  @spec register_metrics(module(), term()) :: :ok
  def register_metrics(module, owner \\ nil) do
    unless is_atom(module) and Code.ensure_loaded?(module) and
             function_exported?(module, :metrics, 0) do
      raise ArgumentError,
            "#{inspect(module)} cannot be registered: it must be a module that exports metrics/0"
    end

    tag = if is_nil(owner), do: module, else: owner
    entry = {tag, module}

    update_entries(fn entries ->
      if entry in entries, do: entries, else: entries ++ [entry]
    end)
  end

  @doc """
  Removes metrics registered under `owner_or_module`. Safe to call during
  `terminate/2` or after a failed `init/1` even when nothing was registered.
  """
  @spec unregister_metrics(term()) :: :ok
  def unregister_metrics(owner_or_module) do
    update_entries(fn entries ->
      Enum.reject(entries, fn
        {owner, module} -> owner == owner_or_module or module == owner_or_module
        module -> module == owner_or_module
      end)
    end)
  end

  defp update_entries(update) do
    :global.trans(
      {@registered, self()},
      fn ->
        entries = raw_entries()
        updated = update.(entries)
        if updated != entries, do: :persistent_term.put(@registered, updated)
        :ok
      end,
      [node()]
    )
  end

  @doc "Returns the modules registered via `register_metrics/1,2`."
  @spec registered_metrics() :: [module()]
  def registered_metrics do
    raw_entries()
    |> Enum.map(fn
      {_owner, module} -> module
      module -> module
    end)
    |> Enum.uniq()
  end

  defp raw_entries, do: :persistent_term.get(@registered, [])

  @doc "Forgets every module given to `register_metrics/1`. For tests."
  @spec reset_registered_metrics() :: :ok
  def reset_registered_metrics, do: update_entries(fn _ -> [] end)

  @doc """
  Every metric: upstream's own, then each registered module's.

  Returns an empty list when telemetry is disabled.
  """
  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    if enabled?() do
      upstream_metrics() ++ Enum.flat_map(registered_metrics(), & &1.metrics())
    else
      []
    end
  end

  defp upstream_metrics do
    [
      # Phoenix Metrics
      summary("phoenix.endpoint.start.system_time",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.start.system_time",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.exception.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.socket_connected.duration",
        unit: {:native, :millisecond}
      ),
      sum("phoenix.socket_drain.count"),
      summary("phoenix.channel_joined.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.channel_handled_in.duration",
        tags: [:event],
        unit: {:native, :millisecond}
      ),

      # Database Metrics
      summary("goodbase.repo.query.total_time",
        unit: {:native, :millisecond},
        description: "The sum of the other measurements"
      ),
      summary("goodbase.repo.query.decode_time",
        unit: {:native, :millisecond},
        description: "The time spent decoding the data received from the database"
      ),
      summary("goodbase.repo.query.query_time",
        unit: {:native, :millisecond},
        description: "The time spent executing the query"
      ),
      summary("goodbase.repo.query.queue_time",
        unit: {:native, :millisecond},
        description: "The time spent waiting for a database connection"
      ),
      summary("goodbase.repo.query.idle_time",
        unit: {:native, :millisecond},
        description:
          "The time the connection spent waiting before being checked out for the query"
      ),

      # Cache Metrics
      summary("goodbase.cache.command.stop.duration",
        tags: [:command],
        unit: {:native, :millisecond}
      ),
      counter("goodbase.cache.command.exception.count",
        tags: [:command]
      ),

      # Debug log: entries lost before and after admission, and entries pruned
      counter("goodbase.debug_log.dropped.count", tags: [:reason]),
      counter("goodbase.debug_log.write_failed.count", tags: [:reason]),
      sum("goodbase.debug_log.retention.deleted"),

      # Horde cluster node events
      counter("goodbase.horde.node.up.count"),
      counter("goodbase.horde.node.rejected.count"),
      counter("goodbase.horde.node.down.count"),

      # Rate limiting
      counter("goodbase.rate_limit.denied.count", tags: [:bucket]),

      # VM Metrics
      summary("vm.memory.total", unit: {:byte, :kilobyte}),
      summary("vm.total_run_queue_lengths.total"),
      summary("vm.total_run_queue_lengths.cpu"),
      summary("vm.total_run_queue_lengths.io")
    ]
  end

  @measurements {__MODULE__, :periodic_measurements}

  @doc "Registers measurement callbacks, including after the poller has started."
  @spec register_periodic_measurements([mfa()] | mfa()) :: :ok
  def register_periodic_measurements(callbacks) do
    entries = List.wrap(callbacks)
    Enum.each(entries, &validate_callback!/1)
    current = :persistent_term.get(@measurements, [])
    updated = Enum.uniq(current ++ entries)
    if updated != current, do: :persistent_term.put(@measurements, updated)
    :ok
  end

  defp validate_callback!({mod, fun, args})
       when is_atom(mod) and is_atom(fun) and is_list(args) do
    unless Code.ensure_loaded?(mod) and function_exported?(mod, fun, length(args)),
      do: raise(ArgumentError, "invalid measurement #{inspect(mod)}.#{fun}/#{length(args)}")
  end

  defp validate_callback!(_), do: raise(ArgumentError, "expected a measurement MFA")

  @doc "Invokes all registered measurements in the poller."
  @spec run_periodic_measurements() :: :ok
  def run_periodic_measurements do
    Enum.each(:persistent_term.get(@measurements, []), &run_measurement/1)
  end

  defp run_measurement({mod, fun, args}) do
    apply(mod, fun, args)
  catch
    _, _ ->
      require Logger
      Logger.warning("Periodic measurement failed: #{inspect(mod)}.#{fun}/#{length(args)}")
  end

  @doc "Clears registered periodic measurements in tests."
  @spec reset_periodic_measurements() :: :ok
  def reset_periodic_measurements do
    :persistent_term.erase(@measurements)
    :ok
  end
end
