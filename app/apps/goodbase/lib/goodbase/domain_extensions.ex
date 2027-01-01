defmodule GoodBase.DomainExtensions do
  @moduledoc "Configuration and callback validation for domain extension modules."

  alias GoodBase.{Authorization, Extensions, MCP, Plugins}
  alias GoodBase.Plugins.Registration

  @domains %{
    notification_source: {GoodBase.Notifications.Source, :extra_notification_sources},
    settings_source: {GoodBase.Settings.Source, :extra_settings_sources},
    email_template_source: {GoodBase.EmailTemplates.Source, :extra_email_template_sources},
    feature_flag_source: {GoodBase.FeatureFlags.Source, :extra_feature_flag_sources},
    storage_uploader: {GoodBase.Storage.Uploader, :extra_storage_uploaders},
    hook_source: {GoodBase.Hooks.Source, :extra_hook_sources},
    hook_provider: {GoodBase.Hooks.Provider, :extra_hook_providers},
    rule_provider: {nil, :extra_rule_providers},
    feature_source: {GoodBase.Features.Source, :extra_feature_sources}
  }

  @doc "A host entry with the same stable key replaces or disables a native slot."
  @spec enabled?(Registration.t()) :: boolean()
  def enabled?(%{kind: kind, key: key} = row) when is_map_key(@domains, kind) do
    {_, registry} = Map.fetch!(@domains, kind)
    not overridden?(registry, key) and configured?(kind, row.options.module)
  end

  def enabled?(%{kind: :mcp_component, key: key} = row) do
    registry =
      if MCP.audience(row) == :admin, do: :extra_admin_mcp_components, else: :extra_mcp_components

    not overridden?(registry, key)
  end

  def enabled?(_), do: true

  defp configured?(:rule_provider, module),
    do: not function_exported?(module, :configured?, 0) or module.configured?()

  defp configured?(_, _), do: true

  defp overridden?(registry, key) do
    Enum.any?(Application.get_env(:goodbase, registry, []), fn {slot, _} ->
      Atom.to_string(slot) == key
    end)
  end

  @doc "Returns admitted domain modules in installation order."
  @spec native(Registration.kind()) :: [module()]
  def native(kind) do
    catalog = if is_map_key(@domains, kind), do: Plugins.snapshot(), else: Plugins.current()

    if catalog,
      do: for(row <- Registration.list(catalog, kind), enabled?(row), do: row.options.module),
      else: []
  end

  @doc "Validates native domain callbacks before registry composition."
  @spec validate!(Registration.t()) :: :ok
  def validate!(%Registration{kind: :permission_feature, options: %{module: module}}),
    do: validate!([module], Authorization.Feature)

  def validate!(%Registration{kind: :mcp_component} = row), do: MCP.validate_component!(row)

  def validate!(%Registration{kind: :rule_provider, options: %{module: module}}) do
    unless function_exported?(module, :choices, 0), do: raise(ArgumentError, "missing choices/0")
    :ok
  end

  def validate!(%Registration{kind: kind, options: %{module: module}}) do
    {behaviour, _} = Map.fetch!(@domains, kind)
    validate!([module], behaviour)
  end

  @doc "Checks candidate permissions and tools against host registrations before publication."
  @spec validate_catalog!(Plugins.Catalog.t()) :: :ok
  def validate_catalog!(catalog) do
    Authorization.Catalog.validate!()

    for kind <- Map.keys(@domains) do
      Extensions.unique!(Enum.map(Registration.list(catalog, kind), & &1.key), kind)
    end

    for {kind, registry} <- [
          notification_source: GoodBase.Notifications.Catalog,
          settings_source: GoodBase.Settings.Catalog,
          email_template_source: GoodBase.Templates.Catalog,
          feature_flag_source: GoodBase.FeatureFlags.Catalog,
          storage_uploader: GoodBase.Storage.Catalog
        ],
        Registration.list(catalog, kind) != [] do
      registry.validate!()
    end

    MCP.validate_components!(Registration.list(catalog, :mcp_component))
  end

  @doc "Combines named optional registrations with a domain's primary list."
  @spec entries(module(), atom(), atom(), list()) :: list()
  def entries(context, key, extras, default \\ []) do
    configured = Application.get_env(:goodbase, context, []) |> Keyword.get(key, default)

    unless is_list(configured), do: raise(ArgumentError, "#{key} must be a list")
    Extensions.entries(extras) ++ configured
  end

  @doc "Requires a unique list of modules implementing all behaviour callbacks."
  @spec validate!([module()], module()) :: :ok
  def validate!(modules, behaviour) do
    Extensions.unique!(modules, behaviour)
    Enum.each(modules, &validate_callbacks!(&1, behaviour))
  end

  defp validate_callbacks!(module, behaviour) do
    callbacks =
      behaviour.behaviour_info(:callbacks) -- behaviour.behaviour_info(:optional_callbacks)

    unless is_atom(module) and Code.ensure_loaded?(module) and
             Enum.all?(callbacks, fn {name, arity} ->
               function_exported?(module, name, arity)
             end) do
      raise ArgumentError, "#{inspect(module)} must implement #{inspect(behaviour)}"
    end
  end
end
