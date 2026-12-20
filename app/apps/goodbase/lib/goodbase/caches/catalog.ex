defmodule GoodBase.Caches.Catalog do
  @moduledoc """
  Registry of caches exposed in `/admin/caches`.

  Lists the upstream caches (`"app"`, `"oauth"`, `"settings"`), any optional-app
  caches under `config :goodbase, :extra_caches` (keyword map so optional apps
  and user config merge cleanly), and any user-app caches under
  `config :goodbase, GoodBase.Caches, caches: [...]`.

  Because `config/config.exs` and `config/user_app.exs` are evaluated before
  `apps/goodbase` compiles, configure caches and namespaces as plain keyword
  lists or maps (and `{Module, :function}` MFAs for `:match` or `:enabled_fn`).
  `%GoodBase.Caches.Spec{}` and `%GoodBase.Caches.Namespace{}` structs are also
  accepted when registered at runtime.

      config :goodbase, GoodBase.Caches,
        app_namespaces: [
          [
            id: "products",
            label: "Products",
            description: "Cached product catalog lookups",
            match: :product
          ]
        ],
        caches: [
          [
            id: "catalog",
            name: "Product catalog",
            kind: :nebulex,
            module: MyApp.CatalogCache
          ]
        ]
  """

  alias GoodBase.Caches.{Adapter, Namespace, Spec}
  alias GoodBase.Settings.Catalog, as: SettingsCatalog

  @id_format ~r/\A[a-z][a-z0-9_-]{0,62}\z/
  @reserved_namespace_ids ["other"]
  @kinds [:nebulex, :settings, :custom]
  @spec_keys Spec
             |> struct(id: "", name: "", kind: :nebulex, module: __MODULE__)
             |> Map.keys()
             |> List.delete(:__struct__)
  @spec_required [:id, :name, :kind, :module]
  @namespace_keys Namespace
                  |> struct(id: "", label: "", match: :_)
                  |> Map.keys()
                  |> List.delete(:__struct__)
  @namespace_required [:id, :label, :match]

  @doc "All registered caches in display order."
  @spec list() :: [Spec.t()]
  def list do
    raw_specs() |> Enum.map(&normalize_spec!/1)
  end

  @doc "The registered cache with `id`, or `:error`."
  @spec fetch(term()) :: {:ok, Spec.t()} | :error
  def fetch(id) when is_binary(id) do
    case Enum.find(list(), &(&1.id == id)) do
      nil -> :error
      spec -> {:ok, spec}
    end
  end

  def fetch(_other), do: :error

  @doc """
  Validates every registered cache spec and namespace. Raises `ArgumentError` on
  duplicate IDs, malformed IDs, reserved namespace IDs, unknown keys, or invalid
  options.
  """
  @spec validate!() :: :ok
  def validate! do
    ids =
      raw_specs()
      |> Enum.map(&normalize_spec!/1)
      |> Enum.map(&validate_spec!/1)

    case ids -- Enum.uniq(ids) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate cache id #{inspect(dup)}"
    end
  end

  defp raw_specs do
    upstream_caches() ++ extra_caches() ++ configured_caches()
  end

  defp upstream_caches do
    [
      %Spec{
        id: "app",
        name: "Application cache",
        description:
          "Shared read-through Nebulex cache for feature flags, templates, OAuth metadata, and product data.",
        kind: :nebulex,
        module: GoodBase.Cache,
        inspectable?: true,
        clearable?: true,
        enabled_fn: {GoodBase.Cache, :enabled?},
        settings_path: "/admin/settings?section=cache",
        namespaces: app_namespaces() ++ extra_app_namespaces() ++ configured_app_namespaces()
      },
      %Spec{
        id: "oauth",
        name: "OAuth cache",
        description:
          "Boruta replicated cache for OAuth access tokens, refresh tokens, clients, and scopes.",
        kind: :nebulex,
        module: Boruta.Cache,
        inspectable?: false,
        clearable?: true,
        namespaces: oauth_namespaces()
      },
      %Spec{
        id: "settings",
        name: "Settings cache",
        description:
          "Local ETS mirror of database settings overrides, kept in sync across nodes and reloaded periodically.",
        kind: :settings,
        module: GoodBase.Settings.Cache,
        inspectable?: true,
        clearable?: false,
        reloadable?: true,
        settings_path: "/admin/settings",
        namespaces: settings_namespaces()
      }
    ]
  end

  defp app_namespaces do
    [
      %Namespace{
        id: "feature_flags",
        label: "Feature flags",
        description: "Cached feature flag state and account allowlists",
        match: :feature_flag
      },
      %Namespace{
        id: "templates",
        label: "Templates",
        description: "Cached template overrides, layouts, and parsed Liquid ASTs",
        match: {GoodBase.Templates, :cache_key?}
      },
      %Namespace{
        id: "oauth_metadata",
        label: "OAuth metadata",
        description: "Cached Client ID Metadata Documents fetched by URL",
        match: :oauth_metadata
      }
    ]
  end

  defp oauth_namespaces do
    [
      %Namespace{
        id: "tokens",
        label: "Tokens",
        description: "Cached OAuth access tokens, authorization codes, and refresh tokens",
        match: Boruta.Oauth.Token,
        redact_values?: true
      },
      %Namespace{
        id: "clients",
        label: "Clients",
        description: "Cached OAuth client records",
        match: Boruta.Oauth.Client,
        redact_values?: true
      },
      %Namespace{
        id: "scopes",
        label: "Scopes",
        description: "Cached OAuth scope lists",
        match: Boruta.Oauth.Scope,
        redact_values?: true
      }
    ]
  end

  defp settings_namespaces do
    for source <- SettingsCatalog.sources() do
      %Namespace{
        id: source.key(),
        label: source.name(),
        description: source_description(source),
        match: source.key() <> ":"
      }
    end
  end

  defp source_description(source) do
    if function_exported?(source, :description, 0), do: source.description(), else: nil
  end

  defp extra_caches do
    :goodbase
    |> Application.get_env(:extra_caches, [])
    |> Keyword.values()
    |> Enum.reject(&(&1 in [nil, false]))
  end

  defp configured_caches do
    :goodbase
    |> Application.get_env(GoodBase.Caches, [])
    |> Keyword.get(:caches, [])
  end

  defp extra_app_namespaces do
    for {_, entries} <- Application.get_env(:goodbase, :extra_app_namespaces, []),
        entries not in [nil, false],
        entry <- if(Keyword.keyword?(entries), do: [entries], else: List.wrap(entries)),
        do: entry
  end

  defp configured_app_namespaces do
    :goodbase
    |> Application.get_env(GoodBase.Caches, [])
    |> Keyword.get(:app_namespaces, [])
  end

  defp normalize_spec!(%Spec{} = spec) do
    unless is_list(spec.namespaces) do
      raise ArgumentError, "cache #{inspect(spec.id)} namespaces must be a list"
    end

    %{spec | namespaces: Enum.map(spec.namespaces, &normalize_namespace!(spec.id, &1))}
  end

  defp normalize_spec!(attrs) when is_list(attrs) or is_map(attrs) do
    map = to_attr_map!(attrs, "cache spec")
    check_keys!(map, @spec_keys, @spec_required, "cache spec")
    spec = struct!(Spec, map)
    normalize_spec!(spec)
  end

  defp normalize_spec!(other) do
    raise ArgumentError,
          "expected %GoodBase.Caches.Spec{}, keyword list, or map, got: #{inspect(other)}"
  end

  defp normalize_namespace!(_cache_id, %Namespace{} = ns), do: ns

  defp normalize_namespace!(cache_id, attrs) when is_list(attrs) or is_map(attrs) do
    map = to_attr_map!(attrs, "namespace in cache #{inspect(cache_id)}")

    check_keys!(
      map,
      @namespace_keys,
      @namespace_required,
      "namespace in cache #{inspect(cache_id)}"
    )

    struct!(Namespace, map)
  end

  defp normalize_namespace!(cache_id, other) do
    raise ArgumentError,
          "expected %GoodBase.Caches.Namespace{}, keyword list, or map in cache #{cache_id}, got: #{inspect(other)}"
  end

  defp to_attr_map!(%_{} = struct, label) do
    raise ArgumentError, "invalid #{label}: unexpected struct #{inspect(struct)}"
  end

  defp to_attr_map!(map, _label) when is_map(map), do: map

  defp to_attr_map!(list, label) when is_list(list) do
    if Keyword.keyword?(list) do
      Map.new(list)
    else
      raise ArgumentError, "invalid #{label}: expected keyword list or map, got: #{inspect(list)}"
    end
  end

  defp check_keys!(map, allowed, required, label) do
    case Map.keys(map) -- allowed do
      [] ->
        :ok

      unknown ->
        raise ArgumentError, "unknown option(s) #{inspect(unknown)} in #{label}"
    end

    case required -- Map.keys(map) do
      [] ->
        :ok

      missing ->
        raise ArgumentError, "missing required option(s) #{inspect(missing)} in #{label}"
    end
  end

  defp validate_spec!(%Spec{id: id, name: name, kind: kind, module: module} = spec) do
    unless is_binary(id) and Regex.match?(@id_format, id) do
      raise ArgumentError, "invalid cache id #{inspect(id)}"
    end

    unless is_binary(name) and String.trim(name) != "" do
      raise ArgumentError, "cache #{inspect(id)} needs a non-empty name"
    end

    unless kind in @kinds do
      raise ArgumentError,
            "cache #{inspect(id)} has invalid kind #{inspect(kind)}, expected one of #{inspect(@kinds)}"
    end

    unless is_atom(module) do
      raise ArgumentError, "cache #{inspect(id)} module must be a module atom"
    end

    Adapter.validate!(spec)
    validate_enabled_fn!(id, spec.enabled_fn)

    ns_ids = Enum.map(spec.namespaces, &validate_namespace!(id, &1))

    case ns_ids -- Enum.uniq(ns_ids) do
      [] -> id
      [dup | _] -> raise ArgumentError, "duplicate namespace #{inspect(dup)} in cache #{id}"
    end
  end

  defp validate_enabled_fn!(_id, nil), do: :ok
  defp validate_enabled_fn!(_id, fun) when is_function(fun, 0), do: :ok

  defp validate_enabled_fn!(id, {mod, fun}) when is_atom(mod) and is_atom(fun) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, fun, 0) do
      :ok
    else
      raise ArgumentError,
            "cache #{inspect(id)} enabled_fn #{inspect({mod, fun})} is not an exported 0-arity function"
    end
  end

  defp validate_enabled_fn!(id, other) do
    raise ArgumentError, "cache #{inspect(id)} has invalid enabled_fn #{inspect(other)}"
  end

  defp validate_namespace!(cache_id, %Namespace{id: id, label: label, match: match}) do
    unless is_binary(id) and Regex.match?(@id_format, id) do
      raise ArgumentError, "invalid namespace id #{inspect(id)} in cache #{cache_id}"
    end

    if id in @reserved_namespace_ids do
      raise ArgumentError, "namespace id #{inspect(id)} is reserved in cache #{cache_id}"
    end

    unless is_binary(label) and String.trim(label) != "" do
      raise ArgumentError, "namespace #{inspect(id)} in cache #{cache_id} needs a non-empty label"
    end

    validate_matcher!(cache_id, id, match)

    id
  end

  defp validate_matcher!(_cache_id, _id, match)
       when is_atom(match) or is_binary(match) or is_function(match, 1),
       do: :ok

  defp validate_matcher!(cache_id, id, {mod, fun}) when is_atom(mod) and is_atom(fun) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, fun, 1) do
      :ok
    else
      raise ArgumentError,
            "namespace #{inspect(id)} in cache #{cache_id} matcher #{inspect({mod, fun})} is not an exported 1-arity function"
    end
  end

  defp validate_matcher!(cache_id, id, match) do
    raise ArgumentError,
          "namespace #{inspect(id)} in cache #{cache_id} has invalid matcher #{inspect(match)}"
  end
end
