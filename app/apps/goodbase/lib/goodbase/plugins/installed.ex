defmodule GoodBase.Plugins.Installed do
  @moduledoc "Activation metadata from the same immutable installation as hook dispatch."
  @behaviour GoodBase.Plugins.ActivationCatalog
  alias GoodBase.{Plugins, Repo}
  alias GoodBase.Plugins.{Catalog, Configuration, Manifest, Schema, SurfaceCatalog}

  @doc "Binds a policy name to the host's exact registration and action grants."
  def policy_actions!(row, grants) do
    key = {row.kind, row.key, row.options.policy}
    actions = is_non_struct_map(grants) && Map.get(grants, key)

    Manifest.validate!(
      is_non_struct_map(actions) and map_size(actions) > 0,
      "#{row.plugin_id}.policy"
    )

    actions
  end

  @doc "Translates built-in extensions once, before publication."
  @spec build!(Catalog.t()) :: map()
  def build!(catalog) do
    validators = Catalog.validators()

    entries =
      Map.new(catalog.by_id, fn {id, plugin} ->
        ext = plugin.extensions
        {version, fields} = Configuration.schema!(plugin)
        {slots, grants} = Configuration.slots!(plugin, fields)

        validate_extensions!(id, ext, validators)
        surface = SurfaceCatalog.build!(plugin, catalog.by_id)

        {id,
         %{
           activation: plugin.activation,
           native: plugin.registrations != [],
           contract_id: plugin.contract_id,
           settings_version: version,
           capabilities: plugin.capabilities -- Map.keys(surface.missing),
           settings: fields,
           secret_slots: slots,
           dependencies: %{},
           grants: grants,
           workers: surface.workers,
           surface: surface,
           overrides: for(h <- plugin.handlers, h.kind == :resolve, into: %{}, do: {h.id, h.key}),
           live: for(h <- plugin.handlers, h.mode == :live, do: h.id)
         }}
      end)

    tools =
      for {_, entry} <- entries, {_, op} <- entry.surface.operations, op["tool"], do: op["tool"]

    Manifest.unique!(tools, "surfaces.tool")
    entries
  end

  @doc "Rejects custom catalogs that would grant a different contract or capability set."
  @spec validate_custom!(Catalog.t(), map()) :: :ok
  def validate_custom!(catalog, entries) do
    Enum.each(catalog.by_id, fn {id, plugin} ->
      entry = entries[id]

      Manifest.validate!(
        is_map(entry) and entry[:contract_id] == plugin.contract_id and
          is_list(entry[:capabilities]) and
          Enum.sort(entry.capabilities) == Enum.sort(plugin.capabilities),
        "#{id}.activation catalog"
      )
    end)
  end

  defp validate_extensions!(id, ext, validators) do
    unless ext["settings"] == %{"version" => 1, "fields" => %{}} and
             ext["secret_slots"] == [] and
             (ext["choices"] == [] or
                validators[:choices] in [nil, GoodBase.Hooks.RuleEngine.Choices]) and
             (ext["workers"] == [] or is_nil(validators[:workers])) and
             (ext["surfaces"] == [] or is_nil(validators[:surfaces])) do
      raise ArgumentError, "#{id} extensions require a configured activation catalog"
    end
  end

  @impl true
  def entries, do: Plugins.catalog().activation

  @impl true
  def ready?(_account, id) do
    plugin = Map.fetch!(Plugins.catalog().by_id, id)

    to_string(Application.spec(plugin.app, :vsn)) == plugin.version and
      Schema.ready?(Repo, plugin)
  end
end
