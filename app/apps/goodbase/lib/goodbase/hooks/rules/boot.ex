defmodule GoodBase.Hooks.RuleEngine.Boot do
  @moduledoc "Binds trusted host rule providers to the admitted hook and package contracts."
  alias GoodBase.Hooks.DeliveryAdapter
  alias GoodBase.Hooks.RuleEngine.{Adapter, Delivery}
  alias GoodBase.Plugins.Activation

  @doc "Checks all rule declarations before publishing the candidate runtime."
  @spec configure!(keyword(), map(), map()) :: keyword()
  def configure!(opts, plugins, catalog) do
    opts = providers!(opts)
    rules = Keyword.get(opts, :rules)
    choices = if match?({Adapter, _}, rules), do: elem(rules, 1), else: %{}

    for {id, plugin} <- plugins.by_id, row <- plugin.extensions["choices"] do
      validate_declaration!(id, row, choices)
    end

    for {{key, _}, choice} <- choices do
      validate!(choice, catalog.definitions[key], plugins)
    end

    if match?({Adapter, _}, rules), do: ports(opts), else: opts
  end

  defp validate_declaration!(id, row, choices) do
    key = row["hook"]
    action = row["id"]
    version = row["version"]

    case choices[{key, action}] do
      %{handler: %{action_provider: ^id, action_version: ^version} = h} ->
        unless {key, {:plugin, id}, action} in h.capabilities,
          do: raise(ArgumentError, "missing rule capability #{id}.#{action}")

      _ ->
        raise ArgumentError, "unknown or incompatible rule choice #{id}.#{action}"
    end
  end

  defp providers!(opts) do
    case Keyword.get(opts, :rule_providers, []) do
      [] ->
        opts

      modules ->
        if Keyword.has_key?(opts, :rules), do: raise(ArgumentError, "conflicting rule providers")
        choices = Enum.flat_map(modules, & &1.choices())
        Keyword.put(opts, :rules, {Adapter, Adapter.build!(choices)})
    end
  end

  defp validate!(choice, definition, plugins) do
    h = choice.handler

    unless definition &&
             Enum.all?(choice.fields, fn {_, field} ->
               compatible?(definition.input[field.source], field)
             end),
           do: raise(ArgumentError, "invalid rule projection #{h.key}.#{h.id}")

    for {_, {:plugin, id}, cap} <- h.capabilities do
      unless plugins.by_id[id] && cap in plugins.by_id[id].capabilities,
        do: raise(ArgumentError, "unknown capability #{id}.#{cap}")
    end

    validate_provider!(h, plugins)
  end

  defp validate_provider!(%{action_provider: :host}, _), do: :ok

  defp validate_provider!(h, plugins) do
    entries = get_in(plugins.by_id, [h.action_provider, :extensions, "choices"]) || []

    unless Enum.any?(entries, &(&1["id"] == h.id and &1["hook"] == h.key)),
      do: raise(ArgumentError, "undeclared package choice #{h.key}.#{h.id}")
  end

  defp compatible?({:nullable, type}, field),
    do: field[:nullable] == true and compatible?(type, field)

  defp compatible?(:string, field), do: field.type in [:string, :uuid, :enum]
  defp compatible?(type, field), do: type == field.type

  defp ports(opts) do
    opts = Keyword.put_new(opts, :activation, {Activation, nil})

    case opts[:delivery] do
      {DeliveryAdapter, config} ->
        gate =
          case config[:with_effect] do
            nil -> &Delivery.with_effect/3
            fun -> Delivery.compose(fun)
          end

        Keyword.put(opts, :delivery, {DeliveryAdapter, Keyword.put(config, :with_effect, gate)})

      _ ->
        opts
    end
  end
end
