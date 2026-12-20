defmodule GoodBase.CatalogContributions do
  @moduledoc """
  Static, host-only additions to the domain catalogs. Each handler returns
  ordered %{"id" => id} items. IDs select trusted entries, never module names
  or atoms supplied by the handler. For example:

      config :goodbase, GoodBase.CatalogContributions,
        entries: %{"views.pages" => %{"orders" => MyApp.OrdersPage}}

  Entries for authorization.default_roles are role templates. The other
  entries are modules. The host collects once before validating the domain
  catalogs and publishes the result with the hooks runtime.
  """
  @behaviour GoodBase.Hooks.Source
  alias GoodBase.{DomainExtensions, Hooks, Plugins}
  alias GoodBase.FeatureFlags.GroupCatalog
  alias GoodBase.Hooks.{Context, Definition, Dispatcher, Runtime}
  alias GoodBase.Hooks.RuleEngine.Boot

  @sites [
    {"auth.methods", :key},
    {"feature_flags.groups", :groups},
    {"templates.filters", nil},
    {"authorization.features", :permissions},
    {"authorization.default_roles", nil},
    {"notifications.sources", :kinds},
    {"notifications.channels", :key},
    {"templates.kinds", :key},
    {"templates.sources", :templates},
    {"settings.sources", :settings},
    {"feature_flags.sources", :flags},
    {"storage.uploaders", :key},
    {"views.pages", :key},
    {"webmcp.tools", :tools}
  ]

  @impl true
  def hooks do
    for {key, _} <- @sites do
      %Definition{
        key: key,
        version: 1,
        kind: :contribute,
        scope: :installation,
        input: %{},
        output: %{"id" => :string}
      }
    end
  end

  @doc "Collects host entries from the source index before rule permission checks."
  @spec collect!(keyword(), Hooks.Catalog.t()) :: map()
  def collect!(opts, index) do
    catalog = Hooks.Catalog.register!(index, Keyword.take(opts, [:providers]))
    snapshot = collect!(%Runtime{catalog: catalog})

    with {Plugins, plugins} <- opts[:admission],
         [_ | _] <- Plugins.Registration.list(plugins, :rule_provider) do
      with_snapshot(snapshot, fn ->
        configured = Boot.configure!(opts, plugins, index)
        Hooks.Catalog.bind_rules!(catalog, configured[:rules])
      end)
    end

    snapshot
  end

  @doc "Collects entries from an isolated or already registered runtime."
  @spec collect!(Runtime.t()) :: map()
  def collect!(runtime) do
    entries = Application.get_env(:goodbase, __MODULE__, []) |> Keyword.get(:entries, %{})

    for {key, callback} <- @sites,
        handlers = runtime.catalog.handlers[key],
        into: %{handlers: runtime.catalog.handlers} do
      unless runtime.catalog.sources[__MODULE__] == hooks(),
        do: raise(ArgumentError, "missing catalog source for #{key}")

      values = runtime |> dispatch!(key) |> Enum.map(&resolve!(entries, key, &1))

      if Enum.uniq(values) != values, do: raise(ArgumentError, "duplicate #{key} contribution")
      {key, %{entries: values, bridges: bridges(handlers, callback)}}
    end
  end

  defp bridges(handlers, callback) do
    for handler <- handlers,
        {mod, ^callback} <- handler.legacy,
        do: {mod, callback, handler.provider, handler.id}
  end

  defp resolve!(entries, key, %{"id" => id}) do
    case get_in(entries, [key, id]) do
      nil -> raise ArgumentError, "unknown #{key} contribution ID"
      value -> value
    end
  end

  defp dispatch!(runtime, key) do
    case Dispatcher.contribute(runtime, Context.installation!(nil), key, %{}) do
      {:ok, items} -> items
      {:error, error} -> raise ArgumentError, "#{key} handler #{error.handler_id}: #{error.code}"
    end
  end

  @doc """
  Runs a standalone release or seed task with the configured host entries.
  Call in the process executing the task, after loading application config.
  Ecto runs each migration in a separate process. In a standalone migration,
  use this inside `up/0` or `down/0`, for example

      GoodBase.CatalogContributions.with_installation!(fn ->
        GoodBase.Authorization.grant_to_template_roles(:member, ["orders:view"])
      end)
  """
  @spec with_installation!((-> result)) :: result when result: term()
  def with_installation!(fun) do
    if snapshot() do
      fun.()
    else
      {opts, plugins, index} = Hooks.prepare!()

      Plugins.with_candidate(plugins, fn ->
        run_installation!(plugins, collect!(opts, index), fun)
      end)
    end
  end

  defp run_installation!(plugins, candidate, fun) do
    with_snapshot(candidate, fn ->
      Plugins.validate_catalog!(plugins)
      validate_installation!(candidate)
      fun.()
    end)
  end

  @doc "Checks contributed entries against domain catalogs in standalone builds."
  @spec validate_installation!(map()) :: :ok
  def validate_installation!(candidate) when map_size(candidate) == 0, do: :ok

  def validate_installation!(_) do
    GoodBase.Authorization.Catalog.validate!()
    GoodBase.Notifications.Catalog.validate!()
    GoodBase.Templates.Catalog.validate!()
    GoodBase.Views.Catalog.validate!()
    GoodBase.WebMCP.Registry.validate!()
    GoodBase.Storage.Catalog.validate!()
    GoodBase.Auth.Catalog.validate!()
    GoodBase.Settings.Catalog.validate!()
    GroupCatalog.validate!()
    GoodBase.FeatureFlags.Catalog.validate!()
  end

  @doc "Runs boot checks against a candidate without publishing it to other processes."
  @spec with_snapshot(map(), (-> result)) :: result when result: term()
  def with_snapshot(snapshot, fun) do
    previous = Process.put(__MODULE__, snapshot)

    try do
      fun.()
    after
      if previous, do: Process.put(__MODULE__, previous), else: Process.delete(__MODULE__)
    end
  end

  @native %{
    "notifications.sources" => :notification_source,
    "templates.sources" => :email_template_source,
    "settings.sources" => :settings_source,
    "feature_flags.sources" => :feature_flag_source,
    "storage.uploaders" => :storage_uploader
  }

  @doc "Returns registered handlers during candidate validation without rebuilding the runtime."
  @spec handlers(String.t()) :: list()
  def handlers(key), do: get_in(snapshot(), [:handlers, key]) || []

  @doc "Reads only a candidate or published snapshot, never initiating hooks discovery."
  @spec entries(String.t()) :: list()
  def entries(key) do
    contributed = get_in(snapshot(), [key, :entries]) || []

    native_entries(key) ++ contributed
  end

  defp native_entries(key) do
    case @native[key] do
      nil -> []
      kind -> DomainExtensions.native(kind)
    end
  end

  defp snapshot do
    Process.get(__MODULE__) || Map.get(:persistent_term.get(Hooks, %{}), :catalog_contributions)
  end

  @doc "Rejects cross-registration without changing legacy-only duplicate policies."
  @spec validate!(String.t(), [module()]) :: :ok
  def validate!(key, legacy) do
    bridges = get_in(snapshot(), [key, :bridges]) || []

    direct = legacy ++ native_entries(key)

    for {mod, callback, provider, id} <- bridges,
        {^mod, slot} <- Enum.with_index(direct) do
      raise ArgumentError,
            "#{key} #{inspect(provider)} #{id} overlaps legacy slot #{slot} #{inspect(mod)}.#{callback}/0"
    end

    native = entries(key)

    Enum.each(Enum.with_index(native), fn {mod, slot} ->
      reject_overlap!(key, mod, legacy, "legacy")
      reject_overlap!(key, mod, Enum.take(native, slot), "contribution")
    end)

    :ok
  end

  defp reject_overlap!(key, mod, seen, origin) do
    for {old, slot} <- Enum.with_index(seen), mod == old or same_key?(mod, old) do
      raise ArgumentError,
            "#{key} contribution #{inspect(mod)} overlaps #{origin} slot #{slot} #{inspect(old)}"
    end
  end

  defp same_key?(mod, old) do
    is_atom(mod) and is_atom(old) and Code.ensure_loaded?(mod) and Code.ensure_loaded?(old) and
      function_exported?(mod, :key, 0) and function_exported?(old, :key, 0) and
      mod.key() == old.key()
  end
end
