defmodule GoodBase.Plugins.Catalog do
  @moduledoc "Immutable plugin descriptors. Dependency order never determines callback priority."
  alias GoodBase.Hooks
  alias GoodBase.Hooks.RuleEngine.Choices

  alias GoodBase.Plugins.{
    ActivationCatalog,
    Installed,
    LifecyclePolicy,
    Manifest,
    Registration,
    Runtime,
    SurfaceCatalog
  }

  import GoodBase.Plugins.Manifest, only: [validate!: 2, unique!: 2]

  defstruct lifecycle: %{},
            umbrella_workloads: [],
            native_workloads: %{},
            pgflow_groups: [],
            selected_workloads: MapSet.new(),
            activation: %{},
            by_id: %{},
            handlers: %{},
            requires: %{},
            dependents: %{},
            order: [],
            retained: []

  @type descriptor :: %{
          required(:id) => String.t(),
          required(:activation) => :installation | :managed | :account,
          required(:inbound_webhooks) => [map()],
          required(:app) => atom(),
          required(:entry) => module(),
          required(:registrations) => [Registration.t()],
          required(:adapter) => module(),
          required(:version) => String.t(),
          required(:grants) => [String.t()],
          required(:contract_id) => String.t(),
          required(:capabilities) => [String.t()],
          required(:schema) =>
            nil | %{prefix: String.t(), label: String.t(), target: pos_integer()},
          optional(atom()) => term()
        }
  @type edges :: %{optional(String.t()) => [String.t()]}
  @type t :: %__MODULE__{
          lifecycle: map(),
          umbrella_workloads: [GoodBase.Workloads.Source.key()],
          native_workloads: %{optional(String.t()) => [GoodBase.Workloads.Source.key()]},
          pgflow_groups: [map()],
          selected_workloads: MapSet.t(),
          activation: map(),
          by_id: %{optional(String.t()) => descriptor()},
          handlers: %{optional({String.t(), String.t()}) => Hooks.Handler.t()},
          requires: edges(),
          dependents: edges(),
          order: [String.t()],
          retained: [map()]
        }

  @doc "Builds without publishing or reading account state."
  @spec build!([map()], Hooks.Catalog.t()) :: t()
  def build!(records, %Hooks.Catalog{} = index),
    do: resolve!(load!(records), index, [])

  @doc "Rejects duplicate identities before calling package registration callbacks."
  def load!(records) do
    loaded = Enum.map(records, &Manifest.load!/1)
    unique!(Enum.map(loaded, & &1.id), "id")
    unique!(Enum.map(loaded, & &1.entry), "entry")
    Enum.map(loaded, &Manifest.prepare!/1)
  end

  @doc "Resolves loaded records and freezes migration-only identities."
  @spec resolve!([map()], Hooks.Catalog.t(), [map()]) :: t()
  def resolve!(records, index, retained) do
    frozen = Enum.map(retained, &retain!/1)
    unique!(Enum.map(records ++ frozen, & &1.id), "id")
    unique!(Enum.map(records, & &1.entry), "entry")
    plugins = Enum.map(records, &descriptor!(&1, index))
    unique!(for(p <- plugins ++ frozen, p.schema, do: p.schema.prefix), "schema.prefix")
    by_id = Map.new(plugins, &{&1.id, &1})

    for p <- plugins,
        row <- p.registrations,
        row.capability,
        slot <- ~w(workers surfaces),
        op <- p.extensions[slot],
        op["id"] == row.capability,
        op["provider"],
        not Map.has_key?(by_id, op["provider"]) do
      raise ArgumentError, "#{p.id}.#{row.kind}.capability unavailable"
    end

    edges = Map.new(plugins, &{&1.id, dependencies!(&1, by_id)})

    reverse =
      Map.new(edges, fn {id, _} -> {id, Enum.sort(for {p, deps} <- edges, id in deps, do: p)} end)

    handlers = for p <- plugins, h <- p.handlers, into: %{}, do: {{p.id, h.id}, h}

    catalog = %__MODULE__{
      by_id: by_id,
      handlers: handlers,
      requires: edges,
      dependents: reverse,
      order: sort(edges, []),
      retained: frozen
    }

    Registration.validate_mounts!(catalog)
    Runtime.validate_placements!(catalog)
    %{catalog | lifecycle: LifecyclePolicy.budgets!(catalog)}
  end

  defp retain!(r) do
    keys = [:id, :app, :owner, :migration, :prefix, :target]

    validate!(
      is_non_struct_map(r) and Enum.sort(Map.keys(r)) == Enum.sort(keys) and
        Manifest.qualified?(r.id),
      "retained_migrations"
    )

    Manifest.application!(r)
    Map.put(r, :schema, Manifest.schema!(r, %{"prefix" => r.prefix, "target" => r.target}))
  end

  defp descriptor!(r, index) do
    p = Manifest.resolve!(r, index.definitions)
    unique!(for(h <- p.handlers, h.kind == :resolve, do: h.key), "#{p.id}.overrides")
    receivers = receivers!(p)

    ext =
      extensions!(%{p | extensions: Map.put(p.extensions, :inbound_webhooks, receivers)}, index)

    m = p.manifest

    contract =
      m
      |> Map.drop(["version", "host_api"])
      |> Map.put("activation", Atom.to_string(p.activation))
      |> Map.put("extensions", ext)
      |> Map.put("services", Enum.sort(p.grants))
      |> Map.put("requires", Enum.sort_by(m["requires"], & &1["id"]))
      |> Map.put("handlers", Enum.map(m["handlers"], &normalize/1))
      |> Map.put("callback_version", p.callback_version)

    legacy = Enum.map(p.handlers, & &1.id) ++ capability_ids(ext)
    {rows, ids} = Registration.resolve!(p, legacy)

    contract =
      if rows == [],
        do: contract,
        else: Map.put(contract, "registrations", Enum.map(rows, &Registration.public/1))

    Map.merge(p, %{
      registrations: rows,
      contract_id: digest(contract),
      inbound_webhooks: receivers,
      extensions: ext,
      public: contract,
      capabilities: ids
    })
  end

  defp normalize(%{"fields" => fields} = h), do: %{h | "fields" => Enum.sort(fields)}
  defp normalize(h), do: h

  defp receivers!(p) do
    declarations = Map.get(p.extensions, :inbound_webhooks, [])
    validate!(Hooks.Schema.proper_list?(declarations), "#{p.id}.inbound_webhooks")

    Enum.each(declarations, fn
      %{id: id, handler: handler, version: version} = row when map_size(row) == 3 ->
        validate!(
          Hooks.Schema.id?(id) and is_atom(handler) and handler not in [nil, true, false] and
            Hooks.Schema.positive?(version),
          "#{p.id}.inbound_webhooks"
        )

      _ ->
        raise ArgumentError, "invalid plugin #{p.id}.inbound_webhooks"
    end)

    Enum.sort_by(declarations, & &1.id)
  end

  @doc "Combines optional extension registrations with host validators."
  @spec validators() :: keyword()
  def validators do
    optional = Application.get_env(:goodbase, :extra_plugin_validators, [])
    host = Application.get_env(:goodbase, GoodBase.Plugins, [])[:validators] || []
    Keyword.merge(optional, host) |> Enum.reject(fn {_, module} -> module in [nil, false] end)
  end

  defp extensions!(p, index) do
    validators = validators()

    sources =
      for source <- Map.get(p.extensions, :sources, []),
          d <- Map.fetch!(index.sources, source),
          do: %{"key" => d.key, "version" => d.version}

    defaults = %{
      settings: %{"version" => 1, "fields" => %{}},
      secret_slots: [],
      workers: [],
      choices: [],
      surfaces: [],
      inbound_webhooks: []
    }

    ext =
      Map.new(defaults, fn {slot, default} ->
        value = Map.get(p.extensions, slot, default)
        validator = validators[slot]
        builtin = builtin?(slot, validator)

        validate!(
          value == default or builtin or (is_atom(validator) and not is_nil(validator)),
          "#{p.id}.#{slot} missing validator"
        )

        normalized =
          cond do
            value == default -> default
            builtin -> normalize_builtin!(p.id, slot, value, index)
            true -> custom!(validator, p.id, value)
          end

        {Atom.to_string(slot), normalized}
      end)

    validate!(
      Enum.map(ext["inbound_webhooks"], &{&1["id"], &1["version"]}) ==
        Enum.map(p.extensions.inbound_webhooks, &{&1.id, &1.version}),
      "#{p.id}.inbound_webhooks"
    )

    extra = capability_ids(ext)
    validate!(Enum.all?(extra, &Hooks.Schema.id?/1), "#{p.id}.capabilities")
    unique!(Enum.map(p.handlers, & &1.id) ++ extra, "#{p.id}.capabilities")
    Map.put(ext, "sources", sources)
  rescue
    e in ArgumentError ->
      reraise e, __STACKTRACE__

    _ ->
      reraise ArgumentError,
              [message: "invalid plugin #{p.id}.extensions or capabilities"],
              __STACKTRACE__
  end

  defp normalize_builtin!(_, :choices, value, index),
    do: Choices.normalize!(value, index.definitions)

  defp normalize_builtin!(id, slot, value, _), do: SurfaceCatalog.normalize!(id, slot, value)

  defp builtin?(slot, validator),
    do:
      slot in [:workers, :surfaces, :choices] and is_nil(validator) and
        ActivationCatalog.adapter(:catalog) == Installed

  defp custom!(validator, id, value) do
    validator.validate!(id, value)
  catch
    _, _ -> raise ArgumentError, "invalid plugin #{id}.extensions or capabilities"
  end

  defp capability_ids(ext) do
    for k <- ~w(workers choices surfaces inbound_webhooks),
        row <- Map.fetch!(ext, k),
        do: Map.fetch!(row, "id")
  end

  @doc "Canonical JSON digest for normalized string-keyed data."
  @spec digest(term()) :: String.t()
  def digest(data), do: :crypto.hash(:sha256, json(data)) |> Base.encode16(case: :lower)

  defp json(m) when is_non_struct_map(m) do
    pairs = for {k, v} when is_binary(k) <- Enum.sort(m), do: [Jason.encode!(k), ":", json(v)]
    validate!(length(pairs) == map_size(m), "contract keys")
    ["{", Enum.intersperse(pairs, ","), "}"]
  end

  defp json(l) when is_list(l), do: ["[", Enum.intersperse(Enum.map(l, &json/1), ","), "]"]

  defp json(x) when is_binary(x) or is_number(x) or is_boolean(x) or is_nil(x),
    do: Jason.encode!(x)

  defp json(_), do: raise(ArgumentError, "invalid contract data")

  defp dependencies!(p, by_id) do
    Enum.sort(
      for d <- p.manifest["requires"] do
        id = d["id"]
        path = "#{p.id}.requires -> #{id}"
        validate!(by_id[id], path)
        validate!(allowed_provider?(p.activation, by_id[id].activation), "#{path} activation")
        Manifest.compatible!(by_id[id].version, d["version"], path)
        id
      end
    )
  end

  defp allowed_provider?(:installation, provider), do: provider == :installation
  defp allowed_provider?(:managed, provider), do: provider in [:installation, :managed]
  defp allowed_provider?(:account, _), do: true

  defp sort(edges, out) when map_size(edges) == 0, do: Enum.reverse(out)

  defp sort(edges, out) do
    ready = for {id, []} <- edges, do: id
    id = Enum.min(ready, fn -> cycle!(edges, Enum.min(Map.keys(edges)), []) end)
    rest = Map.new(Map.delete(edges, id), fn {p, deps} -> {p, List.delete(deps, id)} end)
    sort(rest, [id | out])
  end

  defp cycle!(edges, id, path) do
    if id in path,
      do: raise(ArgumentError, "plugin cycle " <> Enum.join(Enum.reverse([id | path]), " -> "))

    cycle!(edges, hd(edges[id]), [id | path])
  end

  @doc "Finds an admitted plugin."
  @spec fetch(t(), String.t()) :: {:ok, descriptor()} | :error
  def fetch(c, id), do: Map.fetch(c.by_id, id)
  @doc "Finds a stable handler address."
  @spec fetch_handler(t(), String.t(), String.t()) :: {:ok, Hooks.Handler.t()} | :error
  def fetch_handler(c, id, h), do: Map.fetch(c.handlers, {id, h})
  @doc "Lists data-only contracts in lifecycle order."
  @spec public(t()) :: [map()]
  def public(c),
    do:
      Enum.map(c.order, fn id ->
        p = c.by_id[id]
        Map.merge(p.public, %{"contract_id" => p.contract_id, "version" => p.version})
      end)
end
