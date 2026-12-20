defmodule GoodBaseWeb.PluginProviders do
  @moduledoc "Binds named command palette slots to the same installation's hook provider."
  alias GoodBase.{CatalogContributions, Extensions, Plugins}
  alias GoodBase.Plugins.Registration
  alias GoodBaseWeb.CommandPalette.Named

  @doc "Slot syntax is checked by registration admission before handlers are registered."
  @spec validate!(Registration.t()) :: :ok
  def validate!(%Registration{kind: :command_palette_provider}), do: :ok

  @doc "Rejects unknown, ambiguous and foreign named slots before publication."
  @spec validate_catalog!(Plugins.Catalog.t()) :: :ok
  def validate_catalog!(catalog) do
    slots = Registration.list(catalog, :command_palette_provider)
    providers = Registration.list(catalog, :hook_provider)
    handlers = CatalogContributions.handlers("command_palette.providers")
    Extensions.unique!(Enum.map(slots, & &1.key), :command_palette_provider)
    Extensions.unique!(Enum.map(slots, & &1.options.hook), :command_palette_provider)

    for row <- slots do
      owners = for p <- providers, p.plugin_id == row.plugin_id, do: p.options.module
      matches = Enum.filter(handlers, &(&1.id == row.options.hook))

      unless valid_slot?(matches, owners) do
        raise ArgumentError,
              "unknown command palette slot #{row.options.hook} for #{row.plugin_id}"
      end
    end

    :ok
  end

  defp valid_slot?([%{callback: Named, legacy: [], provider: provider}], owners) do
    provider in owners and
      (function_exported?(provider, :commands, 1) or function_exported?(provider, :search, 2))
  end

  defp valid_slot?(_, _), do: false

  @doc "Preserves host slot ordering, replacements and false overrides."
  @spec slots() :: list()
  def slots do
    key = :extra_command_palette_providers
    extras = Extensions.entries(key, :goodbase_web)
    keys = for {slot, _} <- Application.get_env(:goodbase_web, key, []), do: Atom.to_string(slot)

    native =
      for row <- Registration.list(Plugins.current(), :command_palette_provider),
          row.key not in keys,
          Plugins.Cache.installation_enabled?(row.plugin_id),
          do: {:hook, row.options.hook}

    extras ++ native
  end
end
