defmodule GoodBase.Plugins.LifecyclePolicy do
  @moduledoc """
  Host limits are child shutdown ceilings in milliseconds configured per plugin
  under `lifecycle_limits: %{key => ms}` on its `:extra_plugins` record.
  The owner needs a further 1,500 ms. Selection gates startup, never admission.
  """
  alias GoodBase.Plugins
  alias GoodBase.Plugins.{Manifest, Registration}

  @default 5_000
  @margin 1_500

  @doc "Resolves a runtime request without changing account or cluster fencing deadlines."
  def resolve!(%{kind: :runtime, options: options} = row, limits) do
    startup = Map.get(options, :startup, :async)
    timeout = Map.get(options, :shutdown_ms, @default)
    limit = Map.get(limits, row.key, @default)
    workload = options[:workload]

    Manifest.validate!(
      is_integer(limit) and is_integer(timeout) and timeout > 0 and timeout <= limit and
        timeout <= 4_294_967_295 - @margin,
      "runtime.shutdown_ms"
    )

    Manifest.validate!(
      startup == :async or
        (startup == :required and options.scope == :node),
      "runtime.startup"
    )

    %{
      startup: startup,
      workload: workload,
      shutdown_ms: timeout,
      owner_shutdown_ms: timeout + @margin
    }
  end

  @doc "Freezes host-approved budgets before runtime selection."
  def budgets!(catalog) do
    Map.new(Registration.list(catalog, :runtime), fn row ->
      limits = Map.get(catalog.by_id[row.plugin_id], :lifecycle_limits, %{})
      Manifest.validate!(is_non_struct_map(limits), "lifecycle_limits")
      {{row.plugin_id, row.key}, resolve!(row, limits)}
    end)
  end

  @doc "Total sequential owner shutdown time, including deselected owners that may be draining."
  def max_shutdown_ms, do: max_shutdown_ms(Plugins.current())

  @doc "Calculate the same bound for an offline release catalog."
  def max_shutdown_ms(catalog) do
    for {_, budget} <- catalog.lifecycle, reduce: 0 do
      total -> total + budget.owner_shutdown_ms
    end
  end
end
