defmodule GoodBase.Plugins.Registration do
  @moduledoc "Closed native plugin declarations, separate from v1 manifests."
  @domain ~w(notification_source settings_source email_template_source feature_flag_source storage_uploader hook_source hook_provider rule_provider)a
  @mounts ~w(public_router admin_router browser_router pre_parser_plug)a
  @installation @domain ++
                  ~w(public_router admin_router admin_navigation pre_parser_plug socket root_head root_body browser_plug account_on_mount user_menu command_palette_provider)a
  @new @installation ++ [:workload_source, :feature_source, :pgflow_group]
  @kinds @new ++
           ~w(permission_feature mcp_component browser_router post_session_plug navigation assets api_router channel settings secret_slots services runtime workload data_migration vault_namespace)a
  @doc "All known kinds, including those without an installed consumer."
  def kinds, do: @kinds

  alias GoodBase.Hooks.Schema
  alias GoodBase.Plugins.Installed
  import GoodBase.Plugins.Manifest, only: [validate!: 2, unique!: 2]

  @enforce_keys [:plugin_id, :kind, :key, :capability, :options]
  defstruct @enforce_keys ++ [owns: false, revision: 1, policy_actions: nil]

  @type kind :: unquote(Enum.reduce(@kinds, &{:|, [], [&1, &2]}))
  @type options :: %{optional(atom()) => term()}
  @type t :: %__MODULE__{
          plugin_id: String.t(),
          kind: kind(),
          key: String.t(),
          capability: String.t() | nil,
          options: options(),
          owns: boolean(),
          revision: pos_integer(),
          policy_actions: map() | nil
        }

  @doc "Registrations in provider order, then by key."
  @spec list(GoodBase.Plugins.Catalog.t(), kind()) :: [t()]
  def list(catalog, kind) when kind in @kinds do
    for id <- catalog.order, row <- catalog.by_id[id].registrations, row.kind == kind, do: row
  end

  @doc "Checks the host allowlist and calls the installed consumer's validate!/1."
  def prepare!(p) do
    validators =
      Application.get_env(:goodbase, GoodBase.Plugins, [])[:registration_validators] || []

    rows =
      Enum.map(p.registrations, &parse!(p, &1, validators)) |> Enum.sort_by(&{&1.kind, &1.key})

    unique!(Enum.map(rows, &{&1.kind, &1.key}), "#{p.id}.registrations")
    %{p | registrations: rows}
  end

  @doc "Binds parsed registrations to the resolved legacy capabilities."
  def resolve!(%{registrations: rows} = p, legacy) do
    ids = legacy ++ for r <- rows, r.owns, do: r.capability
    unique!(ids, "#{p.id}.capabilities")

    for r <- rows,
        r.capability,
        do: validate!(r.capability in ids, "#{p.id}.#{r.kind}.capability")

    {rows, ids}
  end

  defp parse!(p, row, validators) do
    kind = row[:kind]
    validate!(kind in p.allowed_kinds, "#{p.id}.allowed_kinds#{admission_fix(kind)}")
    path = "#{p.id}.#{kind}"
    validator = validators[kind]

    validate!(
      is_atom(validator) and Code.ensure_loaded?(validator) and
        function_exported?(validator, :validate!, 1),
      "#{path} unsupported"
    )

    validate!(
      Map.keys(row) -- [:kind, :key, :capability, :options, :owns, :revision] == [] and
        Map.has_key?(row, :capability) and Schema.id?(row[:key]) and
        is_non_struct_map(row[:options]),
      path
    )

    r = struct!(__MODULE__, Map.put(row, :plugin_id, p.id))
    validate!(Schema.positive?(r.revision) and is_boolean(r.owns), "#{path}.revision/owns")

    validate_capability!(r, p.activation, path)
    validate!(options?(kind, r.options, p), "#{path}.options")

    validate_ownership!(p, r, path)
    validate_callbacks!(r)

    r = bind_policy!(r, p.activation, path, Map.get(p, :registration_policies, %{}))
    r = normalize(r)
    validate!(validator.validate!(r) == :ok, path)
    r
  end

  # A plugin version that registers a new kind stops products that upgrade to it.
  defp admission_fix(kind) do
    if kind in kinds(),
      do:
        ": it registers a #{inspect(kind)}, which its :extra_plugins entry doesn't allow. " <>
          "Add #{inspect(kind)} to the entry's allowed_kinds in config/user_app.exs",
      else: ""
  end

  defp validate_ownership!(p, r, path) do
    for key <- [:module, :supervisor, :consumer], Map.has_key?(r.options, key) do
      m = r.options[key]

      validate!(
        m in Application.spec(p.app, :modules) and Code.ensure_loaded?(m),
        "#{path}.module"
      )
    end
  end

  defp validate_capability!(%{kind: kind} = r, mode, path) do
    validate!(mode == :installation or kind not in @installation, "#{path}.installation")
    validate!(mode == :installation or r.options[:startup] != :required, "#{path}.startup")

    infrastructure =
      kind in @new or
        kind in [
          :permission_feature,
          :assets,
          :settings,
          :secret_slots,
          :services,
          :workload,
          :data_migration,
          :vault_namespace
        ] or
        (kind == :runtime and r.options[:scope] != :account)

    validate!(
      if(infrastructure, do: is_nil(r.capability) and not r.owns, else: Schema.id?(r.capability)),
      "#{path}.capability"
    )

    if mode == :installation do
      validate!(
        r.options[:scope] != :account,
        "#{path}.installation"
      )
    end
  end

  defp normalize(%{kind: :services} = r), do: update_in(r.options.ids, &Enum.sort/1)

  defp normalize(%{kind: :secret_slots} = r),
    do:
      update_in(r.options.slots, fn slots ->
        Map.new(slots, fn {name, ids} -> {name, Enum.sort(ids)} end)
      end)

  defp normalize(r), do: r

  defp bind_policy!(%{options: %{policy: policy}} = row, mode, path, policies) do
    validate!(
      mode == :installation and (identifier?(policy) or Schema.id?(policy)),
      "#{path}.policy"
    )

    %{row | policy_actions: Installed.policy_actions!(row, policies)}
  end

  defp bind_policy!(row, _, _, _), do: row

  @doc "Returns the frozen host actions, or nil for the strict default policy."
  def policy!(row), do: row.policy_actions

  @doc "Fetches an explicit host action without a fallback to another action or owner."
  def policy!(row, action) do
    actions = policy!(row)

    validate!(
      is_map(actions) and Map.get(actions, action) not in [nil, false],
      "#{row.plugin_id}.policy.action"
    )

    Map.fetch!(actions, action)
  end

  @callbacks %{
    hook_source: {:hooks, 0},
    hook_provider: {:handlers, 0},
    rule_provider: {:choices, 0},
    workload_source: {:workloads, 0},
    feature_source: {:feature, 0},
    pgflow_group: {:definitions, 0}
  }

  defp validate_callbacks!(%{kind: kind, options: %{module: module} = opts}) do
    callback =
      if kind in [:root_head, :root_body], do: {opts.function, 1}, else: @callbacks[kind]

    if callback do
      {name, arity} = callback
      validate!(function_exported?(module, name, arity), "#{kind}.callback")
    end
  end

  defp validate_callbacks!(_), do: :ok

  defp options?(k, %{module: _} = o, _)
       when k in @domain or
              k in [
                :permission_feature,
                :data_migration,
                :vault_namespace,
                :workload_source,
                :feature_source,
                :browser_plug,
                :account_on_mount
              ],
       do: map_size(o) == 1

  defp options?(:mcp_component, %{module: _} = o, _), do: only?(o, [:module, :policy])

  defp options?(:pgflow_group, %{module: _, workload: key} = o, _),
    do: map_size(o) == 2 and workload?(key)

  defp options?(k, %{module: _} = o, _) when k in @mounts,
    do: valid_prefixes?(o)

  defp options?(:api_router, %{module: _, prefix: path} = o, _),
    do: only?(o, [:module, :prefix, :policy]) and path?(path)

  defp options?(:post_session_plug, %{module: _, prefix: path} = o, _),
    do: map_size(o) == 2 and path?(path)

  defp options?(:channel, %{module: _, namespace: n} = o, _),
    do: only?(o, [:module, :namespace, :policy]) and Schema.id?(n)

  defp options?(:socket, %{module: _, path: path, profile: profile} = o, _),
    do: map_size(o) == 3 and path?(path) and identifier?(profile)

  defp options?(k, %{module: _, function: function} = o, _) when k in [:root_head, :root_body],
    do: map_size(o) == 2 and identifier?(function)

  defp options?(:command_palette_provider, %{hook: hook} = o, _),
    do: map_size(o) == 1 and Schema.key?(hook)

  defp options?(:admin_navigation, %{path: path, label: label, item: item} = o, _),
    do:
      only?(o, [:path, :label, :item, :group]) and path?(path) and text?(label) and
        identifier?(item) and identifier?(Map.get(o, :group, :default))

  defp options?(:user_menu, %{path: path, label: label, hide_while_impersonating: hide} = o, _),
    do: map_size(o) == 3 and path?(path) and text?(label) and is_boolean(hide)

  defp options?(:navigation, %{permission: perm, path: path} = o, _),
    do:
      path?(path) and (text?(perm) or (is_nil(perm) and Map.has_key?(o, :policy))) and
        Enum.all?(o, &navigation_option?/1)

  defp options?(:assets, %{js: js, css: css} = o, _),
    do:
      map_size(o) == 2 and Schema.proper_list?(js) and Schema.proper_list?(css) and
        js ++ css != [] and Enum.all?(js ++ css, &relative?/1)

  defp options?(:settings, %{version: v, fields: fields} = o, _),
    do:
      map_size(o) == 2 and Schema.positive?(v) and is_non_struct_map(fields) and
        Enum.all?(fields, &field?/1)

  defp options?(:secret_slots, %{slots: slots} = o, _),
    do:
      map_size(o) == 1 and is_non_struct_map(slots) and
        Enum.all?(slots, fn {id, grants} -> Schema.id?(id) and ids?(grants) end)

  defp options?(:services, %{ids: ids} = o, p),
    do: map_size(o) == 1 and ids?(ids) and Enum.sort(ids) == Enum.sort(p.grants)

  defp options?(:runtime, %{scope: scope, supervisor: _} = o, _),
    do:
      only?(o, [:scope, :supervisor, :workload, :startup, :shutdown_ms]) and
        scope in [:node, :cluster, :account] and
        (not Map.has_key?(o, :workload) or workload?(o.workload))

  defp options?(:workload, %{id: id, consumer: _} = o, _),
    do:
      map_size(o) == 2 and is_atom(id) and id not in [nil, false, true] and
        Schema.id?(Atom.to_string(id))

  defp options?(_, _, _), do: false

  defp navigation_option?({k, _}) when k in [:permission, :path, :policy], do: true
  defp navigation_option?({k, v}) when k in [:label, :section_label, :icon], do: text?(v)
  defp navigation_option?({k, v}) when k in [:item, :section], do: identifier?(v)
  defp navigation_option?({:order, v}), do: is_integer(v)
  defp navigation_option?({:hide_while_impersonating, v}), do: is_boolean(v)
  defp navigation_option?(_), do: false

  defp only?(options, keys), do: Map.keys(options) -- keys == []
  defp text?(value), do: is_binary(value) and value != ""

  defp identifier?(value),
    do: is_atom(value) and value not in [nil, true, false] and Schema.id?(Atom.to_string(value))

  defp workload?({app, name}), do: identifier?(app) and identifier?(name)
  defp workload?(app), do: identifier?(app)

  defp valid_prefixes?(%{prefix: path} = opts), do: map_size(opts) == 2 and path?(path)

  defp valid_prefixes?(%{prefixes: paths} = opts),
    do:
      map_size(opts) == 2 and Schema.proper_list?(paths) and paths != [] and
        Enum.all?(paths, &path?/1)

  defp valid_prefixes?(_), do: false

  @doc "All claimed paths without rewriting the package declaration."
  def prefixes(%{options: %{prefix: path}}), do: [path]
  def prefixes(%{options: %{prefixes: paths}}), do: paths
  def prefixes(%{kind: :socket, options: %{path: path}}), do: [path]

  @doc "Checks each native mount, including every path in a multi-prefix declaration."
  def validate_mounts!(catalog) do
    claims =
      for kind <- [:socket, :api_router | @mounts],
          row <- list(catalog, kind),
          path <- prefixes(row),
          do: path

    validate_claims!(claims)

    for kind <- [:public_router, :admin_router, :browser_router, :api_router],
        row <- list(catalog, kind),
        function_exported?(row.options.module, :__routes__, 0),
        route <- row.options.module.__routes__() do
      validate!(
        Enum.any?(prefixes(row), &under?(route.path, &1)),
        "#{row.plugin_id}.#{kind}.prefix"
      )
    end

    :ok
  end

  defp validate_claims!(claims) do
    Enum.reduce(claims, [], fn path, previous ->
      validate!(
        not Enum.any?(previous, &overlap?(path, &1)),
        "conflicting prefix #{path}"
      )

      [path | previous]
    end)
  end

  defp overlap?(left, right) do
    Enum.zip(String.split(left, "/"), String.split(right, "/"))
    |> Enum.all?(fn {a, b} -> a == b or ":account_slug" in [a, b] end)
  end

  defp under?(path, prefix), do: path == prefix or String.starts_with?(path, prefix <> "/")

  defp field?({id, f}) do
    Schema.id?(id) and is_non_struct_map(f) and f["type"] in ~w(string integer boolean) and
      Map.keys(f) -- ~w(type required default min max) == [] and
      Enum.all?(Map.values(f), &(is_binary(&1) or is_boolean(&1) or is_integer(&1)))
  end

  defp ids?(ids),
    do:
      Schema.proper_list?(ids) and ids != [] and Enum.all?(ids, &Schema.id?/1) and
        Enum.uniq(ids) == ids

  defp path?("/dashboard/accounts/:account_slug/" <> rest), do: relative?(rest)
  defp path?("/" <> rest), do: relative?(rest)
  defp path?(_), do: false

  defp relative?(path),
    do:
      is_binary(path) and Regex.match?(~r/\A[a-zA-Z0-9_.-]+(?:\/[a-zA-Z0-9_.-]+)*\z/, path) and
        not Enum.any?(String.split(path, "/"), &(&1 in [".", ".."]))

  @public %{
    api_router: [:prefix, :policy],
    browser_router: [:prefix, :prefixes],
    public_router: [:prefix, :prefixes],
    admin_router: [:prefix, :prefixes],
    pre_parser_plug: [:prefix, :prefixes],
    post_session_plug: [:prefix],
    navigation: [
      :path,
      :permission,
      :label,
      :section,
      :section_label,
      :item,
      :icon,
      :order,
      :hide_while_impersonating,
      :policy
    ],
    admin_navigation: [:path, :label, :group, :item],
    user_menu: [:path, :label, :hide_while_impersonating],
    socket: [:path, :profile],
    channel: [:namespace, :policy],
    mcp_component: [:policy],
    assets: [:js, :css],
    settings: [:version, :fields],
    secret_slots: [:slots],
    services: [:ids],
    workload: [:id],
    runtime: [:scope, :startup, :shutdown_ms],
    command_palette_provider: [:hook],
    vault_namespace: []
  }

  defp public_value(v) when is_boolean(v) or is_nil(v), do: v
  defp public_value(v) when is_atom(v), do: Atom.to_string(v)
  defp public_value(v), do: v

  @doc "Keeps executable references private. Consumers bump revision when callbacks change."
  def public(r) do
    options =
      for {k, v} <- Map.take(r.options, Map.get(@public, r.kind, [])),
          into: %{},
          do: {Atom.to_string(k), public_value(v)}

    %{
      "kind" => Atom.to_string(r.kind),
      "key" => r.key,
      "capability" => r.capability,
      "owns" => r.owns,
      "revision" => r.revision,
      "options" => options
    }
  end
end
