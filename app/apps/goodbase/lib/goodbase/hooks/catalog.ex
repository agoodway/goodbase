defmodule GoodBase.Hooks.Catalog do
  @moduledoc "Immutable source and handler index. Explicit inputs build isolated catalogs."
  alias GoodBase.DomainExtensions
  alias GoodBase.Hooks.{Definition, Handler, Provider, Schema, Source}

  defstruct sources: %{}, definitions: %{}, handlers: %{}, actions: %{}

  @type t :: %__MODULE__{}

  @doc "Builds all definitions before consulting providers, admission or rules."
  @spec build!(keyword()) :: t()
  def build!(opts), do: register!(index!(Keyword.get(opts, :sources, [])), opts)

  @doc "Collects and validates sources once before admission."
  def index!(sources) do
    ensure!(
      Schema.proper_list?(sources) and Enum.all?(sources, &is_atom/1),
      Source,
      "expected source modules"
    )

    DomainExtensions.validate!(sources, Source)
    Enum.reduce(sources, %__MODULE__{}, &source!/2)
  end

  @doc "Validates all handlers against an immutable source index."
  def register!(%__MODULE__{definitions: defs} = index, opts) do
    providers = Keyword.get(opts, :providers, [])

    ensure!(
      Schema.proper_list?(providers) and Enum.all?(providers, &is_atom/1),
      Provider,
      "expected provider modules"
    )

    DomainExtensions.validate!(providers, Provider)
    local = Enum.flat_map(providers, &entries!(&1.handlers(), &1, :host, defs))

    plugins =
      case opts[:admission] do
        nil -> []
        {m, s} -> entries!(m.handlers(sorted(defs), s), m, :plugin, defs)
      end

    handlers = local ++ plugins
    unique!(handlers, &identity/1, "duplicate handler")

    unique!(
      Enum.filter(handlers, &(&1.kind == :resolve)),
      &{&1.key, &1.owner},
      "multiple overrides"
    )

    legacy!(local)

    %{
      index
      | handlers: Enum.group_by(Enum.sort_by(handlers, &order/1), & &1.key),
        actions: actions!(opts[:rules], defs)
    }
  end

  @doc "Validates rule actions without invoking source and handler providers again."
  @spec bind_rules!(t(), tuple() | nil) :: t()
  def bind_rules!(catalog, rules), do: %{catalog | actions: actions!(rules, catalog.definitions)}

  defp source!(module, index) do
    records = module.hooks()
    ensure!(Schema.proper_list?(records), module, "expected definitions")

    defs =
      Enum.reduce(records, index.definitions, fn
        %Definition{} = d, acc ->
          ensure!(Schema.exact?(d, %Definition{}), module, "invalid definition record")
          label = label(module, d.key, nil)

          ensure!(
            Schema.key?(d.key) and not Map.has_key?(acc, d.key),
            label,
            "invalid or duplicate key"
          )

          validate_definition!(d, label)
          Map.put(acc, d.key, d)

        _, _ ->
          raise ArgumentError, "#{inspect(module)} expected Definition"
      end)

    %{index | definitions: defs, sources: Map.put(index.sources, module, records)}
  end

  defp validate_definition!(d, label) do
    ensure!(
      Schema.positive?(d.version) and
        d.kind in [:check, :filter, :action, :resolve, :contribute, :emit],
      label,
      "invalid version or kind"
    )

    ensure!(
      d.scope in [:installation, :account] and
        Schema.subset?(
          d.consumers,
          if(d.scope == :installation, do: [:host], else: [:host, :plugin, :rule])
        ),
      label,
      "invalid scope or consumers"
    )

    ensure!(
      Schema.schema?(d.input) and
        (is_nil(d.description) or (is_binary(d.description) and String.valid?(d.description))),
      label,
      "invalid input or description"
    )

    ensure!(
      if(d.kind == :filter,
        do: Schema.subset?(d.writable, Map.keys(d.input)),
        else: d.writable == []
      ),
      label,
      "invalid writable fields"
    )

    ensure!(
      if(d.kind in [:resolve, :contribute], do: Schema.schema?(d.output), else: is_nil(d.output)),
      label,
      "invalid output"
    )

    ensure!(event_options?(d), label, "invalid delivery options")
  end

  defp event_options?(%{kind: :emit} = d) do
    d.scope == :account and Schema.subset?(d.delivery, [:live, :durable]) and
      is_binary(d.source) and String.valid?(d.source) and
      Regex.match?(~r/\A\/(?!\/)[^\s?#]*\z/, d.source) and
      (d.observation == :none or (d.observation == :account and :live in d.delivery))
  end

  defp event_options?(d), do: d.delivery == [] and d.observation == :none and is_nil(d.source)

  defp entries!(list, m, class, defs) do
    ensure!(Schema.proper_list?(list), m, "expected handlers")
    Enum.with_index(list, fn h, i -> handler!(h, m, class, defs, i) end)
  end

  defp handler!(%Handler{} = h, m, class, defs, i) do
    ensure!(Schema.exact?(h, %Handler{}), m, "invalid handler record")
    label = label(m, h.key, h.id)
    d = defs[h.key]
    ensure!(Schema.id?(h.id) and not is_nil(d), label, "invalid ID or unknown key")

    ensure!(
      h.kind == d.kind and h.version === d.version and is_integer(h.priority),
      label,
      "kind, version or priority mismatch"
    )

    ensure!(class in d.consumers and owner?(class, h, m), label, "unapproved owner or callback")
    ensure!(mode?(h, d), label, "invalid mode")

    ensure!(
      is_atom(h.callback) and Code.ensure_loaded?(h.callback) and
        function_exported?(h.callback, callback_name(h), 2),
      label,
      "missing callback"
    )

    %{h | provider: m, index: i}
  end

  defp handler!(_, m, _, _, _), do: raise(ArgumentError, "#{inspect(m)} expected Handler")

  defp owner?(:host, h, _),
    do:
      h.owner == :host and h.capabilities == [] and Schema.proper_list?(h.legacy) and
        Enum.all?(h.legacy, &legacy_ref?/1)

  defp owner?(:plugin, %{owner: {:plugin, id}, legacy: [], capabilities: []}, _),
    do: Schema.id?(id)

  defp owner?(:rule, h, m),
    do:
      h.callback == m and h.owner == :host and h.legacy == [] and
        Schema.positive?(h.action_version) and
        (h.kind != :emit or h.mode == :durable) and valid_capabilities?(h)

  defp owner?(_, _, _), do: false

  defp legacy_ref?({m, f}), do: is_atom(m) and is_atom(f)

  defp legacy_ref?(_), do: false

  defp valid_capabilities?(h) do
    Schema.proper_list?(h.capabilities) and Enum.all?(h.capabilities, &capability?/1) and
      Enum.uniq(h.capabilities) == h.capabilities and
      (h.action_provider == :host or
         Enum.any?(h.capabilities, fn {_, {:plugin, id}, _} -> id == h.action_provider end))
  end

  defp capability?({key, {:plugin, id}, handler}),
    do: Schema.key?(key) and Schema.id?(id) and Schema.id?(handler)

  defp capability?(_), do: false

  defp mode?(h, %{kind: :emit} = d), do: h.mode in d.delivery

  defp mode?(h, %{kind: :resolve}), do: h.mode == :override

  defp mode?(h, _), do: h.mode == :sync

  defp actions!(nil, _), do: %{}

  defp actions!({m, s}, defs) do
    actions = m.actions(s)
    ensure!(is_non_struct_map(actions), m, "expected action index")

    Map.new(actions, fn {key, template} ->
      h = handler!(template, m, :rule, defs, nil)
      ensure!(key == {h.key, h.id}, label(m, h.key, h.id), "invalid action index")
      {key, h}
    end)
  end

  defp callback_name(%{kind: :emit}), do: :handle
  defp callback_name(_), do: :call

  defp legacy!(handlers) do
    entries =
      for h <- handlers,
          ref <- Enum.uniq([{h.callback, callback_name(h)} | h.legacy]),
          do: {{h.key, ref}, h}

    Enum.reduce(entries, %{}, fn {ref, h}, acc ->
      other = acc[ref]

      ensure!(
        is_nil(other) or (h.legacy == [] and other.legacy == []),
        label(h.provider, h.key, h.id),
        "overlapping legacy callback"
      )

      Map.put(acc, ref, h)
    end)
  end

  defp unique!(handlers, key, message) do
    Enum.reduce(handlers, MapSet.new(), fn h, seen ->
      ensure!(not MapSet.member?(seen, key.(h)), label(h.provider, h.key, h.id), message)
      MapSet.put(seen, key.(h))
    end)
  end

  defp label(m, key, id),
    do:
      "#{inspect(m)} #{if Schema.key?(key), do: key, else: "<key>"} #{if Schema.id?(id), do: id, else: "<id>"}"

  defp ensure!(false, label, msg), do: raise(ArgumentError, "#{label}: #{msg}")

  defp ensure!(true, _, _), do: :ok

  defp sorted(defs), do: Enum.sort_by(Map.values(defs), & &1.key)

  @doc "Lists public definitions in key order."
  @spec list(t()) :: [Definition.t()]
  def list(c), do: sorted(c.definitions)

  @doc "Looks up an exact key."
  @spec fetch(t(), String.t()) :: {:ok, Definition.t()} | :error
  def fetch(c, key), do: Map.fetch(c.definitions, key)

  @doc "Lists installed handlers without exposing code."
  @spec handlers(t(), String.t()) :: {:ok, [map()]} | :error
  def handlers(c, key) do
    with {:ok, _} <- fetch(c, key), do: {:ok, Enum.map(Map.get(c.handlers, key, []), &summary/1)}
  end

  @doc "Projects public handler metadata."
  def summary(h), do: Map.take(h, [:owner, :id, :priority, :mode])

  @doc "Identifies one installed handler."
  def identity(h), do: {h.key, h.owner, h.id}

  @doc "Returns a deterministic dispatch sort key."
  def order(h), do: {h.priority, owner_order(h.owner), h.id}

  defp owner_order(:host), do: {0, ""}

  defp owner_order({:plugin, id}), do: {1, id}

  defp owner_order({:rule, id}), do: {2, id}
end
