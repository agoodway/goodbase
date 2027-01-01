defmodule GoodBaseWeb.ApiSpec do
  @moduledoc """
  The OpenAPI specification of the whole API, built from the operations
  declared in the API controllers: upstream's routes in `GoodBaseWeb.Router`
  and a user app's routes in the router `GoodBaseWeb.ApiRouter` names.

  Served as JSON at `/api/v1/openapi` and browsable at `/api/v1/docs`.
  `just cli spec` exports only the upstream operations.
  """
  alias GoodBase.Authorization.Rule
  alias GoodBaseWeb.{ApiAccess, ApiRouter, Endpoint, Router}

  alias OpenApiSpex.{
    Components,
    Info,
    OpenApi,
    Operation,
    Parameter,
    Paths,
    Schema,
    SecurityScheme,
    Server
  }

  @retained_platform_apps [
    :goodbase_issues,
    :goodbase_runtime,
    :goodbase_support,
    :goodbase_analytics,
    :goodbase_webhooks,
    :goodbase_realtime,
    :goodbase_search
  ]

  @behaviour OpenApi

  @impl OpenApi
  def spec, do: spec(:all)

  @doc "Builds a scoped document, resolving schemas only for the selected operations."
  @spec spec(:all | :app | :upstream | {:plugin, String.t()}) :: OpenApi.t()
  def spec(scope) do
    opts =
      if scope == :upstream or match?({:plugin, _}, scope),
        do: [],
        else: Application.get_env(:goodbase_web, __MODULE__, [])

    brand =
      case scope do
        :upstream -> "GoodBase"
        {:plugin, plugin_id} -> "GoodBase Plugin (#{plugin_id})"
        _ -> GoodBaseWeb.Brand.name()
      end

    routes = select_scope(routes(), scope)

    spec = %OpenApi{
      servers: Keyword.get(opts, :servers, [Server.from_endpoint(Endpoint)]),
      tags: Keyword.get(opts, :tags, []),
      info: %Info{
        title: "#{brand} API",
        version: Keyword.get(opts, :version, "1.0.0"),
        description: """
        ## Authentication

        Every endpoint needs a Bearer credential, sent as `Authorization: Bearer <token>`:

        - **OAuth 2.1 access tokens** (PKCE, resource `<issuer>/api/v1`) act as the
          signed-in user across all accounts they belong to. User-scoped operations
          (`user_scoped: true`) reject `X-Goodbase-Account`; account-scoped operations
          require `X-Goodbase-Account: <slug>`.
        - **Service account API keys** act as one service account in one account, for
          scripts and servers. People who may manage service accounts create them in the
          account's dashboard. They call only operations marked `service_account: true`
          and must not send `X-Goodbase-Account`.
        - **Service account access tokens** do the same until they expire, which is
          soon: see `expires_in`. The service account's OAuth client gets them from
          `/oauth/token` with the `client_credentials` grant and resource
          `<issuer>/api/v1`.
        - **Admin API keys** are created by superadmins at `/admin/api-keys` without an
          account membership. They call `superadmin: true` operations directly. When
          minted with cross-account access, an admin key may also call account operations
          marked `cross_account: true` by passing `X-Goodbase-Account: <slug>`.

        Each operation lists what it needs under `x-access`:

        - `scope`: the credential must hold it. `api:read` and `api:write` are
          separate; a credential may hold either or both. Missing scope returns
          403 with `WWW-Authenticate: Bearer error="insufficient_scope"`.
        - `permission`: the user's roles in the account must grant it, or the service
          account must hold it. With no `permission`, any member can call it. A caller
          without it gets 403.
        - `service_account`: when `true`, a service account may call this operation.
          Otherwise it gets 403.
        - `user_scoped`: when `true`, the operation acts on the authenticated user
          without selecting an account, and `X-Goodbase-Account` is not allowed.
        - `superadmin`: when `true`, the caller must be a superadmin and
          `X-Goodbase-Account` is not allowed.
        - `superadmin_login`: when `true`, only a superadmin's OAuth access token may
          call this operation. `X-Goodbase-Account` may name any active account.
        - `cross_account`: when `true`, a cross-account admin API key may call
          this operation with `X-Goodbase-Account: <slug>`.
        """
      },
      paths: routes |> Paths.from_routes() |> put_access(routes),
      components: %Components{
        securitySchemes: %{
          "bearerAuth" => %SecurityScheme{
            type: "http",
            scheme: "bearer",
            bearerFormat: "API key or OAuth 2.1 access token",
            description:
              "A service account or admin API key, or an OAuth 2.1 access token issued for `/api/v1`. Calls here need `api:read` or `api:write`."
          }
        }
      },
      security: [%{"bearerAuth" => []}]
    }

    info = %{spec.info | description: Keyword.get(opts, :description, spec.info.description)}

    schemes =
      Map.merge(spec.components.securitySchemes, Keyword.get(opts, :security_schemes, %{}))

    OpenApiSpex.resolve_schema_modules(%{
      spec
      | info: info,
        components: %{spec.components | securitySchemes: schemes}
    })
  end

  # Upstream routes, then the user app's. A user route with the same verb and
  # path as an upstream one never runs (the upstream router matches first), so
  # it is left out. One `from_routes/1` call keeps operation ids unique across
  # both.
  defp routes do
    upstream = Router.__routes__()
    Enum.uniq_by(upstream ++ ApiRouter.routes(), &{&1.verb, &1.path})
  end

  defp select_scope(routes, :all), do: routes

  defp select_scope(routes, {:plugin, plugin_id}) when is_binary(plugin_id) do
    Enum.filter(routes, fn route -> route_plugin_owner(route) == plugin_id end)
  end

  defp select_scope(routes, :upstream) do
    primary = MapSet.new(Router.__routes__())

    Enum.filter(routes, fn route ->
      is_nil(route_plugin_owner(route)) and
        (MapSet.member?(primary, route) or
           Application.get_application(route.plug) in @retained_platform_apps)
    end)
  end

  defp select_scope(routes, :app) do
    primary = MapSet.new(Router.__routes__())

    Enum.filter(routes, fn route ->
      is_nil(route_plugin_owner(route)) and
        not MapSet.member?(primary, route) and
        Application.get_application(route.plug) not in @retained_platform_apps
    end)
  end

  defp route_plugin_owner(%{plugin_registration: %{plugin_id: id}}), do: id

  defp route_plugin_owner(_), do: nil

  defp put_access(paths, routes) do
    index = Map.new(routes, &{{open_api_path(&1.path), &1.verb}, &1})

    Map.new(paths, fn {path, item} ->
      {path,
       Enum.reduce(Map.from_struct(item), item, fn
         {verb, %Operation{} = operation}, item ->
           Map.put(item, verb, with_access(operation, rule_for(index[{path, verb}])))

         _other, item ->
           item
       end)}
    end)
  end

  defp with_access(operation, :public), do: %{operation | security: []}
  defp with_access(operation, nil), do: operation

  defp with_access(operation, rule) do
    access =
      %{"scope" => rule.scope, "permission" => rule.permission}
      |> maybe_put_superadmin(rule)
      |> maybe_put_cross_account(rule)
      |> maybe_put_user_scoped(rule)
      |> maybe_put_service_account(rule)

    operation
    |> Map.put(:extensions, Map.put(operation.extensions || %{}, "x-access", access))
    |> maybe_put_account_header(rule)
  end

  defp maybe_put_superadmin(access, %{superadmin: true}), do: Map.put(access, "superadmin", true)

  defp maybe_put_superadmin(access, %{superadmin_login: true}),
    do: Map.put(access, "superadmin_login", true)

  defp maybe_put_superadmin(access, _rule), do: access

  defp maybe_put_cross_account(access, %{cross_account: true}),
    do: Map.put(access, "cross_account", true)

  defp maybe_put_cross_account(access, _rule), do: access

  defp maybe_put_user_scoped(access, %{user_scoped: true}),
    do: Map.put(access, "user_scoped", true)

  defp maybe_put_user_scoped(access, _rule), do: access

  defp maybe_put_service_account(access, rule) do
    if Rule.accepts_service_account?(rule),
      do: Map.put(access, "service_account", true),
      else: access
  end

  defp maybe_put_account_header(operation, %{superadmin: false, user_scoped: false} = rule) do
    params = operation.parameters || []

    if Enum.any?(params, fn param ->
         param.in == :header and String.downcase(to_string(param.name)) == "x-goodbase-account"
       end) do
      operation
    else
      description =
        if rule.cross_account do
          "Target account slug. Required for OAuth access tokens and cross-account admin API keys; disallowed for service accounts."
        else
          "Target account slug. Required for OAuth access tokens; disallowed for service accounts."
        end

      header = %Parameter{
        name: :"X-Goodbase-Account",
        in: :header,
        required: false,
        description: description,
        schema: %Schema{type: :string}
      }

      %{operation | parameters: params ++ [header]}
    end
  end

  defp maybe_put_account_header(operation, _rule), do: operation

  defp rule_for(nil), do: nil
  defp rule_for(route), do: ApiAccess.rule(route.plug, route.plug_opts)

  # How `OpenApiSpex.Paths` writes a route's path: `:id` becomes `{id}`.
  defp open_api_path(path) do
    path
    |> String.split("/")
    |> Enum.map_join("/", fn
      ":" <> segment -> "{#{segment}}"
      segment -> segment
    end)
  end
end
