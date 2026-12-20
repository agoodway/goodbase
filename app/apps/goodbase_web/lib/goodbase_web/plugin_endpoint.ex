defmodule GoodBaseWeb.PluginEndpoint do
  @moduledoc """
  Host policy for native endpoint, browser and layout registrations.

  A host can relocate a pre-parser plug with :plugin_mounts keyed by
  {plugin_id, key}. Use an absolute path or {app, setting, default}
  to read the package's host-configured path. Boot freezes and validates the effective paths.
  Socket tuples are {plugin_id, key, path, module, :guest | :member}.
  """
  alias GoodBase.Plugins
  alias GoodBase.Plugins.Registration
  alias GoodBaseWeb.{ApiCors, Endpoint, RouterRegistry}

  @slots [:root_head, :root_body, :browser_plug, :account_on_mount, :pre_parser_plug]
  @reserved ["/live", "/api/v1/socket", "/phoenix/live_reload/socket"]

  @doc "Validate the callback used by each installation-only contribution."
  def validate!(%{kind: kind, options: %{module: mod} = opts}) do
    callbacks =
      case kind do
        :socket ->
          socket_options!(opts.path, opts.profile)
          [connect: 1, id: 1, __channel__: 1]

        :account_on_mount ->
          [on_mount: 4]

        slot when slot in [:root_head, :root_body] ->
          [{opts.function, 1}]

        plug when plug in [:pre_parser_plug, :browser_plug] ->
          [init: 1, call: 2]
      end

    unless Enum.all?(callbacks, fn {name, arity} -> function_exported?(mod, name, arity) end),
      do: raise(ArgumentError, "invalid #{kind} callback")

    :ok
  end

  @doc "Collects and validates compile-time plugin sockets from `:extra_plugins` and `:admitted` records."
  def configured_sockets(extra_plugins, plugins_config) do
    records =
      for({_k, record} <- List.wrap(extra_plugins), is_map(record), do: record) ++
        List.wrap(Keyword.get(plugins_config, :admitted, []))

    sockets =
      for record <- records,
          {key, path, module, profile} <- Map.get(record, :sockets, []) do
        {record.id, key, path, module, profile}
      end

    owners = Enum.map(sockets, fn {owner, key, _, _, _} -> {owner, key} end)

    if Enum.uniq(owners) != owners do
      raise ArgumentError, "conflicting plugin socket ownership"
    end

    paths = Enum.map(sockets, &elem(&1, 2))

    if Enum.uniq(paths) != paths do
      raise ArgumentError, "conflicting plugin socket path"
    end

    sockets
  end

  @doc "Check even an empty catalog before Endpoint starts, including after removal."
  def boot! do
    reject_legacy_web_config!()
    catalog = Plugins.catalog()
    GoodBaseWeb.LiveDashboard.verify!(catalog)
    verify_sockets!(catalog, Endpoint.plugin_sockets())
    mounts = mounts(catalog)
    validate_paths!(catalog, mounts)
    :persistent_term.put(__MODULE__, mounts)
  end

  @doc "Reject ambiguous slot ownership and overlapping endpoint claims."
  def validate_catalog!(catalog) do
    reject_legacy_web_config!()

    for kind <- @slots do
      keys = Enum.map(Registration.list(catalog, kind), & &1.key)
      if Enum.uniq(keys) != keys, do: raise(ArgumentError, "duplicate #{kind} key")
    end

    validate_paths!(catalog, mounts(catalog))
  end

  @doc "Validate effective host paths before serving."
  def validate_paths!(catalog, mounts) do
    effective =
      for id <- catalog.order, into: %{} do
        plugin = catalog.by_id[id]
        rows = Enum.map(plugin.registrations, &relocate(&1, mounts))
        {id, %{plugin | registrations: rows}}
      end

    catalog = %{catalog | by_id: effective}
    Registration.validate_mounts!(catalog)

    claims =
      for kind <- [:pre_parser_plug, :socket],
          row <- Registration.list(catalog, kind),
          path <- Registration.prefixes(row) do
        check_path!(path)
        %{method: "*", path: path <> "/*rest", owner: row.plugin_id}
      end

    if claims != [], do: RouterRegistry.validate!(claims)
    :ok
  end

  defp reject_legacy_web_config! do
    for key <- [:plugin_mounts, :plugin_sockets],
        Application.get_env(:goodbase_web, key) != nil do
      raise ArgumentError,
            "legacy :goodbase_web :#{key} is no longer supported; set :mounts / :sockets on each plugin's :extra_plugins record"
    end
  end

  defp mounts(catalog) do
    for id <- catalog.order,
        {key, spec} <- Map.get(catalog.by_id[id], :mounts, %{}),
        into: %{} do
      path =
        case spec do
          {app, setting, default} -> Application.get_env(app, setting, default)
          literal -> literal
        end

      {{id, key}, path}
    end
  end

  defp relocate(%{kind: :pre_parser_plug} = row, mounts) do
    case Map.fetch(mounts, {row.plugin_id, row.key}) do
      {:ok, path} -> %{row | options: %{module: row.options.module, prefix: check_path!(path)}}
      :error -> row
    end
  end

  defp relocate(row, _), do: row

  defp check_path!(path) do
    extra =
      for {prefix, _, _} <- Application.get_env(:goodbase_web, :extra_sockets, []), do: prefix

    unless is_binary(path) and Regex.match?(~r|\A(?:/[a-zA-Z0-9_.-]+)+\z|, path) and
             not Enum.any?(String.split(path, "/"), &(&1 in [".", ".."])) and
             not Enum.any?(@reserved ++ extra, &(under?(path, &1) or under?(&1, path))),
           do: raise(ArgumentError, "invalid or reserved endpoint mount #{inspect(path)}")

    path
  end

  defp under?(path, prefix), do: path == prefix or String.starts_with?(path, prefix <> "/")

  @doc "Only the host chooses transports and origin checks."
  def socket_options!(path, profile) do
    check_path!(path)

    origin =
      case profile do
        :member -> true
        :guest -> {ApiCors, :check_origin?, []}
        _ -> raise ArgumentError, "unknown socket profile"
      end

    [websocket: [check_origin: origin], longpoll: false]
  end

  @doc "Require a bijection with the literal metadata compiled into Phoenix."
  def verify_sockets!(catalog, mounts) do
    expected =
      for row <- Registration.list(catalog, :socket) do
        opts = row.options
        {row.plugin_id, row.key, opts.path, opts.module, opts.profile}
      end

    unless Enum.sort(expected) == Enum.sort(mounts),
      do: raise(ArgumentError, "plugin sockets changed, rebuild Endpoint")

    :ok
  end

  @doc "Configured host entries, including false, take precedence by key; disabled installations fail closed."
  def enabled(kind, config) do
    entries = Application.get_env(:goodbase_web, config, [])
    keys = for {key, _} when is_atom(key) <- List.wrap(entries), do: Atom.to_string(key)

    for row <- RouterRegistry.registrations(kind),
        row.key not in keys,
        Plugins.Cache.installation_enabled?(row.plugin_id),
        do: row
  end

  @doc """
  Fail-closed check for dedicated plugin sockets (`MemberSocket` / `GuestSocket`).

  Returns `true` only when `plugin_id` is admitted and its installation is active.
  If `plugin_id` is not admitted as a native plugin and `app` still runs as an
  umbrella OTP application (`:mod` present), returns `true` during transition.
  """
  @spec socket_enabled?(String.t(), atom()) :: boolean()
  def socket_enabled?(plugin_id, app) when is_binary(plugin_id) and is_atom(app) do
    if Map.has_key?(Plugins.current().by_id, plugin_id) do
      Plugins.Cache.installation_enabled?(plugin_id)
    else
      Application.spec(app, :mod) not in [nil, []]
    end
  rescue
    _ -> false
  end

  @doc "Select raw-body plugs without reading the stream or session."
  def early(conn) do
    mounts = :persistent_term.get(__MODULE__, %{})

    for row <- enabled(:pre_parser_plug, :pre_parser_plugs),
        not Regex.match?(~r/%(?:2f|5c)/i, conn.request_path),
        Enum.any?(Registration.prefixes(relocate(row, mounts)), &under?(conn.request_path, &1)),
        do: {row.options.module, []}
  end

  @doc "Return admitted component captures in catalog order."
  def components(kind) when kind in [:root_head, :root_body] do
    for row <- enabled(kind, kind),
        do: {row.key, Function.capture(row.options.module, row.options.function, 1)}
  end

  def components(_), do: []

  @doc "Run after the configured account hooks, preserving the LiveView halt contract."
  def on_mount(:default, params, session, socket) do
    hooks = enabled(:account_on_mount, :account_on_mount)

    Enum.reduce_while(hooks, {:cont, socket}, fn row, {:cont, current} ->
      case row.options.module.on_mount(:default, params, session, current) do
        {:cont, _} = next -> {:cont, next}
        {:halt, _} = next -> {:halt, next}
      end
    end)
  end
end
