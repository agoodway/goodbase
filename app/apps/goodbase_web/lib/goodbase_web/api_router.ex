defmodule GoodBaseWeb.ApiRouter do
  @moduledoc """
  How a user app adds routes to the JSON API under `/api/v1`.

  The user app writes its own router with `use GoodBaseWeb.ApiRouter` and
  names it in config:

      config :goodbase_web, :api_router, MyAppWeb.ApiRouter

      defmodule MyAppWeb.ApiRouter do
        use GoodBaseWeb.ApiRouter

        scope "/api/v1", MyAppWeb.Api do
          pipe_through :api_authenticated

          get "/widgets", WidgetController, :index
          post "/widgets", WidgetController, :create
        end
      end

  `GoodBaseWeb.Router` forwards every `/api/v1` request that none of its own
  routes takes to that router, after its `:api` pipeline (JSON, CORS and the
  OpenAPI spec) has run. The CORS preflight route already answers `OPTIONS`
  for every API path. `use GoodBaseWeb.ApiRouter` gives the router the same
  `:api_authenticated` pipeline the upstream routes use. Every route pipes
  through it, and its controller declares who may call each action with
  `GoodBaseWeb.ApiAccess`; `:goodbase_web` refuses to start otherwise.

  `GoodBaseWeb.ApiSpec` adds the router's `/api/v1` routes to the one spec,
  so they appear at `/api/v1/openapi` and in `just cli spec`. Paths are
  written in full, `/api/v1` included. The upstream router matches first, so a
  route with the same verb and path as an upstream one never runs and is left
  out of the spec, as are `OPTIONS` routes (the preflight answers those) and
  any route outside the configured prefixes.

  The router is looked up on each request, so the upstream app never depends
  on the user app at compile time.
  """
  @behaviour Plug
  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization.Rule
  alias GoodBase.Plugins
  alias GoodBase.Plugins.Registration
  alias GoodBaseWeb.{ApiAccess, RouterRegistry}

  @doc "Require reachable API actions. Named installation rules are checked against host grants."
  @spec validate!(Registration.t()) :: :ok
  def validate!(%Registration{kind: :api_router, options: %{module: mod}} = row) do
    unless function_exported?(mod, :__routes__, 0) and mod.__routes__() != [] and
             Enum.all?(mod.__routes__(), &reachable?/1),
           do: raise(ArgumentError, "invalid #{row.plugin_id}.api_router routes")

    :ok
  end

  @doc "Validate candidate grants and host collisions before publishing the installation."
  @spec validate_catalog!(Plugins.Catalog.t()) :: :ok
  def validate_catalog!(catalog) do
    RouterRegistry.validate_catalog!(catalog)

    for row <- Registration.list(catalog, :api_router),
        route <- row.options.module.__routes__() do
      validate_route!(row, route)
    end

    :ok
  end

  defp validate_route!(%{policy_actions: actions} = row, route) when is_map(actions) do
    ApiAccess.validate_routes!([route])
    grant = Registration.policy!(row, {route.plug, route.plug_opts})
    rule = ApiAccess.rule(route.plug, route.plug_opts)

    unless grant == action_grant(rule),
      do: raise(ArgumentError, "#{row.plugin_id}.api_router #{route.path} policy mismatch")
  end

  defp validate_route!(row, route) do
    ApiAccess.validate_routes!([route])
    scope = if route.verb in [:get, :head], do: "api:read", else: "api:write"

    case ApiAccess.rule(route.plug, route.plug_opts) do
      %{superadmin_login: true, scope: ^scope} ->
        :ok

      %{user_scoped: false, superadmin: false, cross_account: false, permission: p, scope: ^scope}
      when is_binary(p) ->
        :ok

      _ ->
        raise ArgumentError,
              "#{row.plugin_id}.api_router #{route.path} requires account permission and matching scope"
    end
  end

  defp action_grant(%{superadmin_login: true, scope: scope})
       when scope in ["api:read", "api:write"],
       do: {scope, :superadmin_login}

  defp action_grant(%{
         user_scoped: false,
         cross_account: false,
         superadmin: admin,
         scope: scope,
         permission: permission
       })
       when scope in ["api:read", "api:write"] do
    cond do
      admin -> {scope, :superadmin}
      is_binary(permission) -> {scope, permission}
      scope == "api:read" -> {scope, :membership}
      true -> nil
    end
  end

  defp action_grant(_), do: nil

  @doc "Filter private OpenAPI operations using the same membership policy as dispatch."
  def permitted?(%{registration: %Registration{} = row, permission: nil} = rule, scope, action) do
    match?({:ok, _}, pin_action(scope, row, rule, action))
  end

  def permitted?(rule, scope, _action), do: Rule.permitted?(rule, scope)

  @doc "Pin host-approved nil-permission actions after the API plug resolves credentials and account."
  def pin_action(conn, row) do
    scope = conn.assigns.current_scope
    rule = conn.assigns.api_access_rule
    action = {Phoenix.Controller.controller_module(conn), Phoenix.Controller.action_name(conn)}

    pin_action(scope, row, rule, action)
  end

  # A plugin route with no permission is open to members only. A service account
  # is refused even when the route says `service_account: true`.
  defp pin_action(scope, row, rule, action) do
    if Scope.external_service?(scope),
      do: {:error, :unavailable},
      else: pin_member_action(scope, row, rule, action)
  end

  defp pin_member_action(scope, row, rule, action) do
    case {host_grant(row, rule, action), action_grant(rule)} do
      {{"api:read", :membership}, {"api:read", :membership}} ->
        GoodBaseWeb.PluginMount.membership(scope, row)

      {{scope_name, kind}, {scope_name, kind}} when kind in [:superadmin, :superadmin_login] ->
        if GoodBaseWeb.PluginMount.superadmin?(scope) and
             row in RouterRegistry.registrations(:api_router),
           do: Plugins.Activation.resolve(:installation, row.plugin_id, row.capability),
           else: {:error, :unavailable}

      _ ->
        {:error, :unavailable}
    end
  end

  # Only a superadmin can use such a login, so the host need not name the action.
  defp host_grant(%{policy_actions: nil}, %{superadmin_login: true} = rule, _),
    do: action_grant(rule)

  defp host_grant(row, _, action), do: row.policy_actions[action]

  @prefixes ["/api/v1" | Application.compile_env(:goodbase_web, :extra_api_prefixes, [])]

  @doc "API path prefixes mounted in the upstream router."
  @spec prefixes() :: [String.t()]
  def prefixes, do: @prefixes

  @doc "All configured API routers in dispatch order."
  @spec routers() :: [module()]
  def routers do
    native = for row <- RouterRegistry.registrations(:api_router), do: row.options.module
    host_routers() ++ native
  end

  defp host_routers, do: RouterRegistry.routers(:api_router, :extra_api_routers)

  @doc """
  Turns the module into a router for API routes, with the `:api_authenticated`
  pipeline.
  """
  defmacro __using__(_opts) do
    quote do
      use Phoenix.Router, helpers: false

      import Plug.Conn
      import Phoenix.Controller

      require GoodBaseWeb.ApiRouter

      GoodBaseWeb.ApiRouter.pipelines()
    end
  end

  @doc """
  Defines `:api_authenticated`, which requires credentials except on actions
  explicitly declared public. What the credential may do
  is checked per action by `GoodBaseWeb.ApiAccess`. Upstream's router and
  every user API router define it here, so the two cannot drift apart.
  """
  defmacro pipelines do
    quote do
      pipeline :api_authenticated do
        plug GoodBaseWeb.Plugs.ApiAuth, :require_api_auth
        plug GoodBaseWeb.Plugs.RateLimit, bucket: :api, by: :api_key, format: :json
        plug GoodBaseWeb.Plugs.ConfiguredPlugs, :api_authenticated_plugs
      end
    end
  end

  @doc """
  The user app's API router, from `config :goodbase_web, :api_router`, or nil.
  """
  @spec router() :: module() | nil
  def router, do: List.first(routers())

  @doc """
  The user app's routes that the forward can reach, as
  `Phoenix.Router.__routes__/0` lists them: those under `/api/v1`, except
  `OPTIONS` routes, which the upstream preflight route answers.
  """
  @spec routes() :: [map()]
  def routes do
    host = Enum.flat_map(host_routers(), & &1.__routes__())

    native =
      for row <- RouterRegistry.registrations(:api_router),
          route <- row.options.module.__routes__(),
          do: Map.put(route, :plugin_registration, row)

    Enum.filter(host ++ native, &reachable?/1)
  end

  defp reachable?(%{verb: verb, path: path}),
    do:
      verb != :options and
        Enum.any?(@prefixes, &(path == &1 or String.starts_with?(path, &1 <> "/")))

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case Enum.find(host_routers(), &matches_api_route?(&1, conn)) do
      nil -> dispatch_native(conn)
      router -> router.call(conn, router.init([]))
    end
  end

  defp dispatch_native(conn) do
    case RouterRegistry.lookup(Plugins.catalog(), :api_router, conn) do
      nil ->
        raise Phoenix.Router.NoRouteError, conn: conn, router: GoodBaseWeb.Router

      row ->
        router = row.options.module
        router.call(Plug.Conn.put_private(conn, :plugin_registration, row), router.init([]))
    end
  end

  # A sibling router may also have a general browser catch-all. Such a
  # pattern is outside the routes validated by ApiAccess at startup.
  defp matches_api_route?(router, conn) do
    case GoodBaseWeb.RouterRegistry.route_info(router, conn) do
      %{route: path} -> reachable?(%{path: path, verb: conn.method})
      :error -> false
    end
  end
end
