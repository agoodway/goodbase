defmodule GoodBase.Hooks.Runtime do
  @moduledoc "A validated catalog and state-last ports. Omitted admission and rules are empty."
  alias GoodBase.Hooks.{Activation, Admission, Catalog, Delivery, DeliveryAdapter, Rules}

  alias GoodBase.Hooks.RuleEngine.Adapter
  alias GoodBase.Plugins.Bridge

  defstruct [:catalog_contributions, :plugins, :catalog, :activation, :rules, :delivery]

  @type t :: %__MODULE__{catalog: Catalog.t()}

  @doc "Builds an isolated runtime without publishing it."
  @spec build!(keyword()) :: t()
  def build!(opts), do: build!(opts, Catalog.index!(Keyword.get(opts, :sources, [])))

  @doc "Binds ports to a previously validated source index."
  def build!(opts, index) do
    validate_ports!(opts)
    finish!(opts, Catalog.register!(index, opts))
  end

  @doc "Binds rule actions after the registered handlers have populated domain catalogs."
  @spec bind!(keyword(), Catalog.t()) :: t()
  def bind!(opts, catalog) do
    validate_ports!(opts)
    finish!(opts, Catalog.bind_rules!(catalog, opts[:rules]))
  end

  defp validate_ports!(opts) do
    for {key, behaviour} <- [
          activation: Activation,
          admission: Admission,
          rules: Rules,
          delivery: Delivery
        ],
        Keyword.has_key?(opts, key),
        do: validate!(opts[key], behaviour)
  end

  defp finish!(opts, catalog) do
    for d <- Catalog.list(catalog),
        d.observation == :account,
        do: require_port!(opts, :delivery, d.key)

    handlers = List.flatten(Map.values(catalog.handlers)) ++ Map.values(catalog.actions)

    for h <- handlers do
      label = "#{inspect(h.provider)} #{h.key} #{h.id}"
      if h.owner != :host or h.capabilities != [], do: require_port!(opts, :activation, label)
      if h.kind == :emit, do: require_port!(opts, :delivery, label)
    end

    %__MODULE__{
      plugins: plugins(opts[:admission]),
      catalog: catalog,
      activation: opts[:activation],
      rules: opts[:rules],
      delivery: delivery(opts[:delivery], catalog)
    }
  end

  defp plugins({GoodBase.Plugins, state}), do: state
  defp plugins(_), do: %GoodBase.Plugins.Catalog{}

  defp delivery({DeliveryAdapter, options}, catalog),
    do: DeliveryAdapter.compile!(catalog, options)

  defp delivery(other, _), do: other

  @doc "Invokes a selected handler against the same snapshot that admitted it."
  def call(%{rules: {Adapter, index}}, Adapter, inv, data), do: Adapter.call(inv, data, index)
  def call(rt, Bridge, inv, data), do: Bridge.call(rt.plugins, inv, data)
  def call(_, callback, inv, data), do: callback.call(inv, data)

  @doc "Delivers to the observer from this runtime after binding validation."
  def handle(%{rules: {Adapter, index}}, Adapter, event, target),
    do: Adapter.handle(event, target, index)

  def handle(rt, Bridge, event, target), do: Bridge.handle(rt.plugins, event, target)
  def handle(_, callback, event, target), do: callback.handle(event, target)

  defp require_port!(opts, k, label) do
    unless opts[k], do: raise(ArgumentError, "#{label} requires #{k}")
  end

  defp validate!({m, _}, b) when is_atom(m) do
    required = b.behaviour_info(:callbacks) -- b.behaviour_info(:optional_callbacks)

    unless Code.ensure_loaded?(m) and
             Enum.all?(required, fn {f, a} -> function_exported?(m, f, a) end),
           do: raise(ArgumentError, "#{inspect(m)} must implement #{inspect(b)}")
  end

  defp validate!(_, b), do: raise(ArgumentError, "invalid port for #{inspect(b)}")
end
