defmodule GoodBase.Workloads.Catalog do
  @moduledoc """
  Exact workload declarations from active umbrella apps and admitted plugins. A named key
  does not implicitly declare its app as a separate workload.
  """

  alias GoodBase.PgFlow.PluginGroup
  alias GoodBase.Plugins.{Manifest, Registration}
  alias GoodBase.Workloads.Source

  @core {:goodbase, :pgflow}

  @doc "Freezes runtime declarations outside the public plugin contract before selection."
  @spec resolve!(GoodBase.Plugins.Catalog.t()) :: GoodBase.Plugins.Catalog.t()
  def resolve!(catalog) do
    sources = Registration.list(catalog, :workload_source)
    Manifest.unique!(Enum.map(sources, & &1.options.module), "workload_source")

    declarations =
      for row <- sources, reduce: %{} do
        acc ->
          app = catalog.by_id[row.plugin_id].app
          Manifest.validate!(app != :goodbase, "workload_source.owner")
          keys = Source.declarations!(app, row.options.module)
          Map.update(acc, row.plugin_id, keys, &(keys ++ &1))
      end

    candidate =
      Map.merge(catalog, %{umbrella_workloads: discover!(), native_workloads: declarations})

    keys = list(candidate)
    validate_consumers!(candidate, keys)
    resolved = Map.put(candidate, :pgflow_groups, PluginGroup.resolve!(candidate))
    GoodBase.PgFlow.validate_inventory!(resolved)
    resolved
  end

  defp validate_consumers!(candidate, keys) do
    for kind <- [:runtime, :pgflow_group],
        row <- Registration.list(candidate, kind),
        key = row.options[:workload],
        key != nil do
      app = candidate.by_id[row.plugin_id].app

      named =
        for r <- Registration.list(candidate, :workload),
            r.plugin_id == row.plugin_id,
            do: {app, r.options.id}

      own = Map.get(candidate.native_workloads, row.plugin_id, []) ++ named
      shared = kind == :pgflow_group and key == @core and key in keys
      Manifest.validate!(shared or key in own, "#{row.plugin_id}.#{kind}.workload")
    end
  end

  @doc "Resolves and validates declarations without starting their owners."
  @spec list() :: [Source.key()]
  def list do
    candidate = GoodBase.Plugins.current()
    list(%{candidate | umbrella_workloads: discover!()})
  end

  @doc "Combines active umbrella sources with workloads owned by admitted libraries."
  @spec list(GoodBase.Plugins.Catalog.t()) :: [Source.key()]
  def list(candidate) do
    native =
      for r <- Registration.list(candidate, :workload),
          do: {candidate.by_id[r.plugin_id].app, r.options.id}

    sources = for {_, keys} <- Map.get(candidate, :native_workloads, %{}), key <- keys, do: key
    keys = candidate.umbrella_workloads ++ native ++ sources
    GoodBase.Extensions.unique!(keys, :workload)
    Enum.sort(keys)
  end

  @doc "Reads active umbrella sources once for a new installation."
  @spec discover!() :: [Source.key()]
  def discover! do
    apps = Application.get_env(:goodbase, :active_apps, [])
    sources = Application.get_env(:goodbase, :extra_workloads, [])

    unless Keyword.keyword?(sources),
      do: raise(ArgumentError, "extra_workloads must be a keyword list")

    for {app, source} <- sources,
        source not in [nil, false],
        key <- declarations!(app, source, apps),
        do: key
  end

  @doc "Raises if the exact key is not declared by an active app."
  @spec validate!(term()) :: :ok
  def validate!(key) do
    unless key in list(), do: raise(ArgumentError, "unknown workload #{inspect(key)}")
    :ok
  end

  defp declarations!(app, source, apps) do
    unless app in apps, do: raise(ArgumentError, "inactive workload app #{inspect(app)}")
    Source.declarations!(app, source)
  end
end
