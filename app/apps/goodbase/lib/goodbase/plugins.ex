defmodule GoodBase.Plugins do
  @moduledoc "Host admission port. Boot publishes descriptors with the validated hooks runtime."
  @behaviour GoodBase.Hooks.Admission
  alias GoodBase.{DomainExtensions, Hooks}
  alias GoodBase.Plugins.{ActivationCatalog, Catalog, Installed, Manifest, Registration}

  @doc "Reads the scoped deployment candidate or immutable boot catalog."
  @spec catalog() :: Catalog.t()
  def catalog, do: Process.get(__MODULE__) || Map.fetch!(:persistent_term.get(Hooks), :plugins)

  @doc "Makes candidate surface permissions visible only to the process validating this installation."
  @spec with_candidate(Catalog.t(), (-> result)) :: result when result: term()
  def with_candidate(plugins, fun) do
    previous = Process.put(__MODULE__, plugins)

    try do
      fun.()
    after
      if previous, do: Process.put(__MODULE__, previous), else: Process.delete(__MODULE__)
    end
  end

  @doc "Fresh installation for post-compile consumers such as OpenAPI."
  @spec candidate() :: Catalog.t()
  def candidate do
    {opts, catalog, index} = Hooks.prepare!()

    snapshot =
      with_candidate(catalog, fn -> GoodBase.CatalogContributions.collect!(opts, index) end)

    GoodBase.CatalogContributions.with_snapshot(snapshot, fn ->
      validate_catalog!(catalog)
    end)

    catalog
  end

  @doc "Validation-local candidate, boot snapshot or pre-boot installation."
  @spec current() :: Catalog.t()
  def current, do: snapshot() || candidate()

  @doc "Reads a scoped or published catalog without starting discovery."
  @spec snapshot() :: Catalog.t() | nil
  def snapshot, do: Process.get(__MODULE__) || Map.get(:persistent_term.get(Hooks, %{}), :plugins)

  @doc "Account-independent declarations for permission and tool validation before or after boot."
  @spec surfaces() :: %{optional(String.t()) => map()}
  def surfaces do
    installed = current()

    Map.new(installed.activation, fn {id, entry} ->
      {id, Map.take(entry.surface, [:operations, :permissions, :missing])}
    end)
  end

  @doc "Builds the release and boot catalog without starting services."
  @spec prepare!(keyword()) :: {keyword(), Catalog.t(), Hooks.Catalog.t()}
  def prepare!(opts) do
    key = {__MODULE__, :preparing}
    if Process.get(key), do: raise(ArgumentError, "recursive plugin discovery")
    Process.put(key, true)

    try do
      prepare_catalog!(opts)
    after
      Process.delete(key)
    end
  end

  defp prepare_catalog!(opts) do
    reject_legacy_host_config!()
    records = DomainExtensions.entries(__MODULE__, :admitted, :extra_plugins)

    retained =
      Application.get_env(:goodbase, __MODULE__, []) |> Keyword.get(:retained_migrations, [])

    loaded = Catalog.load!(records)
    sources = Enum.flat_map(loaded, &Map.get(&1.extensions, :sources, []))

    native =
      for p <- loaded,
          r <- p.registrations,
          r.kind == :hook_source,
          DomainExtensions.enabled?(r),
          do: r.options.module

    all = Keyword.fetch!(opts, :sources) ++ sources ++ native
    Manifest.unique!(all, "hook sources")
    index = Hooks.Catalog.index!(all)
    catalog = Catalog.resolve!(loaded, index, retained)

    validate_candidate!(catalog)
    catalog = activate_catalog!(catalog)

    selector = Application.get_env(:goodbase, :workload_selector) || "all"
    catalog = GoodBase.Workloads.Catalog.resolve!(catalog)
    keys = GoodBase.Workloads.Catalog.list(catalog)
    catalog = %{catalog | selected_workloads: GoodBase.Workloads.select!(keys, selector)}

    if loaded == [] do
      {opts, catalog, index}
    else
      if Keyword.has_key?(opts, :admission),
        do: raise(ArgumentError, "conflicting plugin admission")

      opts =
        opts
        |> merge_modules(catalog, :hook_provider, :providers)
        |> merge_modules(catalog, :rule_provider, :rule_providers)
        |> Keyword.merge(sources: all, admission: {__MODULE__, catalog})

      {opts, catalog, index}
    end
  end

  defp merge_modules(opts, catalog, kind, key) do
    modules =
      for row <- Registration.list(catalog, kind),
          DomainExtensions.enabled?(row),
          do: row.options.module

    all = Keyword.get(opts, key, []) ++ modules
    Manifest.unique!(all, key)
    Keyword.put(opts, key, all)
  end

  @doc "Runs registration catalog validators once catalog contributions are collected."
  @spec validate_catalog!(Catalog.t()) :: :ok
  def validate_catalog!(catalog) do
    with_candidate(catalog, fn ->
      validators = Application.get_env(:goodbase, __MODULE__, [])[:registration_validators] || []

      modules =
        for id <- catalog.order,
            row <- catalog.by_id[id].registrations,
            uniq: true,
            do: validators[row.kind]

      for module <- modules,
          Code.ensure_loaded?(module),
          function_exported?(module, :validate_catalog!, 1) do
        :ok = module.validate_catalog!(catalog)
      end

      :ok
    end)
  end

  defp validate_candidate!(catalog) do
    for {slot, module} <- Catalog.validators(),
        key = Atom.to_string(slot),
        Enum.any?(catalog.by_id, fn {_, plugin} -> plugin.extensions[key] not in [nil, []] end) do
      cond do
        Code.ensure_loaded?(module) and function_exported?(module, :validate_candidate!, 1) ->
          module.validate_candidate!(catalog)

        slot == :inbound_webhooks ->
          raise ArgumentError, "missing inbound_webhooks candidate validator"

        true ->
          :ok
      end
    end
  end

  defp activate_catalog!(%{order: []} = catalog), do: catalog

  defp activate_catalog!(catalog) do
    case ActivationCatalog.adapter(:catalog) do
      Installed ->
        %{catalog | activation: Installed.build!(catalog)}

      _ ->
        entries = with_candidate(catalog, &ActivationCatalog.entries/0)
        Installed.validate_custom!(catalog, entries)
        catalog
    end
  end

  @impl true
  def handlers(_, catalog), do: catalog.handlers |> Enum.sort() |> Enum.map(&elem(&1, 1))

  defp reject_legacy_host_config! do
    plugins_cfg = Application.get_env(:goodbase, __MODULE__, [])

    for key <- [:registration_policies, :lifecycle_limits],
        Keyword.has_key?(plugins_cfg, key) do
      raise ArgumentError,
            "legacy GoodBase.Plugins :#{key} is no longer supported; set :#{key} on each plugin's :extra_plugins record"
    end

    runtime_cfg = Application.get_env(:goodbase, GoodBase.Plugins.Runtime, [])

    if Keyword.has_key?(runtime_cfg, :placements) do
      raise ArgumentError,
            "legacy GoodBase.Plugins.Runtime :placements is no longer supported; set :placements on each plugin's :extra_plugins record"
    end
  end
end
