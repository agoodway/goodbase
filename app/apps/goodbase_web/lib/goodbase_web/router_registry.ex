defmodule GoodBaseWeb.RouterRegistry do
  @moduledoc "Ordered downstream routers, with the primary configuration taking precedence over extras."

  @doc "Resolves enabled routers, rejecting registrations that are not Phoenix routers."
  @spec routers(atom(), atom()) :: [module()]
  def routers(primary, extras) do
    entries =
      case Application.get_env(:goodbase_web, primary) do
        nil -> []
        module when is_atom(module) -> [default: module]
        entries -> entries
      end

    extra = Application.get_env(:goodbase_web, extras, [])

    for {_key, module} <- entries ++ Keyword.drop(extra, Keyword.keys(entries)),
        module not in [false, nil] do
      unless is_atom(module) and Code.ensure_loaded?(module) and
               function_exported?(module, :__routes__, 0) do
        raise ArgumentError, "invalid router in #{primary} or #{extras}: #{inspect(module)}"
      end

      module
    end
  end

  @doc "Checks the request against the same decoded path segments Phoenix dispatches."
  @spec match?(module(), Plug.Conn.t()) :: boolean()
  def match?(router, conn), do: route_info(router, conn) != :error

  @doc "Returns Phoenix route metadata for a connection, or :error on a miss."
  @spec route_info(module(), Plug.Conn.t()) :: map() | :error
  def route_info(router, conn) do
    Phoenix.Router.route_info(
      router,
      conn.method,
      Enum.map(conn.path_info, &URI.decode/1),
      conn.host
    )
  end

  alias GoodBase.Plugins.{ActivationCatalog, Registration, Store}

  @plugin_kinds [:browser_router, :admin_router, :public_router, :api_router]

  @doc "Installed declarations for generation or dispatch, independent of account state."
  @spec registrations(Registration.kind()) :: [Registration.t()]
  def registrations(kind), do: Registration.list(GoodBase.Plugins.current(), kind)

  @doc "Finds the registration whose Phoenix router handles the request."
  def lookup(catalog, kind, conn)
      when kind in @plugin_kinds do
    Registration.list(catalog, kind)
    |> Enum.find(fn row -> __MODULE__.match?(row.options.module, conn) end)
  end

  @doc "Pins installation infrastructure to its deployed contract and generation."
  def installation(row) do
    with %{activation: :installation, registrations: rows} <-
           GoodBase.Plugins.current().by_id[row.plugin_id],
         true <- row in rows,
         %{enabled: true, status: :active, mode: :installation} = source <-
           Store.installation(row.plugin_id),
         {:ok, _} <- ActivationCatalog.lookup(source) do
      source.generation
    else
      _ -> nil
    end
  end

  @doc "Checks a candidate against all configured host claims."
  def validate_catalog!(catalog) do
    routes =
      for kind <- @plugin_kinds,
          row <- Registration.list(catalog, kind),
          claim <- route_claims(row.options.module, row.plugin_id <> "." <> row.key) do
        unless Enum.any?(
                 Registration.prefixes(row),
                 &(claim.path == &1 or String.starts_with?(claim.path, &1 <> "/"))
               ),
               do: raise(ArgumentError, "#{row.plugin_id}.#{kind}.prefix")

        claim
      end

    channels =
      for row <- Registration.list(catalog, :channel),
          do: %{namespace: row.options.namespace, owner: row.plugin_id}

    navigation =
      for row <- Registration.list(catalog, :navigation),
          do: %{navigation: row.key, owner: row.plugin_id}

    defaults =
      for row <- Registration.list(catalog, :navigation),
          GoodBaseWeb.PluginNavigation.configurable?(catalog, row),
          into: MapSet.new(),
          do: {row.options.section, row.options.item}

    validate!(routes ++ channels ++ navigation, defaults)
  end

  @doc "Checks new claims without changing precedence between existing routers."
  def validate!(claims), do: validate!(claims, MapSet.new())

  @doc """
  Every router the host dispatches to: Goodbase's, the product's and optional
  apps' browser, public and API routers, then installed plugins' routers.
  """
  @spec all() :: [module()]
  def all do
    host = host()
    plugins = for kind <- @plugin_kinds, row <- registrations(kind), do: row.options.module
    Enum.uniq(host ++ plugins)
  end

  defp host do
    [GoodBaseWeb.Router] ++
      GoodBaseWeb.BrowserRouter.routers() ++
      GoodBaseWeb.BrowserRouter.extra_routers() ++
      routers(:api_router, :extra_api_routers) ++
      routers(:public_browser_router, :extra_public_browser_routers)
  end

  defp validate!(claims, defaults) do
    routes = Enum.flat_map(host(), &route_claims(&1, "host #{inspect(&1)}"))

    names =
      for config <- [:api_channels, :extra_api_channels],
          {name, _} <- Application.get_env(:goodbase_web, config, []),
          GoodBaseWeb.AppChannel.channel_module(to_string(name)),
          do: to_string(name)

    channels = for name <- ["notifications", "app" | names], do: %{namespace: name, owner: "host"}

    nav =
      for {section, group} <- Application.get_env(:goodbase_web, :dashboard_nav, []),
          is_list(group),
          {key, item} <- Keyword.get(group, :items, []),
          item,
          not MapSet.member?(defaults, {section, key}),
          do: %{navigation: key, owner: "host"}

    existing = Enum.map(routes ++ channels ++ nav, &Map.put(&1, :existing, true))
    GoodBaseWeb.RegistrationConflicts.validate!(existing ++ claims)
  end

  defp route_claims(router, owner) do
    for route <- router.__routes__(),
        route.plug not in [GoodBaseWeb.ApiRouter, GoodBaseWeb.BrowserRouter] do
      operation =
        if Code.ensure_loaded?(route.plug) and
             function_exported?(route.plug, :open_api_operation, 1),
           do: OpenApiSpex.Operation.from_route(route)

      %{
        method: route.verb,
        path: route.path,
        operation_id: operation && operation.operationId,
        owner: owner
      }
    end
  end
end
