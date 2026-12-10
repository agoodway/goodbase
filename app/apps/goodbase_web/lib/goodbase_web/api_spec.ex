defmodule GoodBaseWeb.ApiSpec do
  @moduledoc """
  The OpenAPI specification of the whole API, built from the operations
  declared in the API controllers: upstream's routes in `GoodBaseWeb.Router`
  and a user app's routes in the router `GoodBaseWeb.ApiRouter` names.

  Served as JSON at `/api/v1/openapi` and browsable at `/api/v1/docs`.
  `just cli spec` writes the same document from this module.
  """
  alias GoodBaseWeb.{ApiAccess, ApiRouter, Endpoint, Router}
  alias OpenApiSpex.{Components, Info, OpenApi, Operation, Paths, SecurityScheme, Server}

  @behaviour OpenApi

  @impl OpenApi
  def spec do
    OpenApiSpex.resolve_schema_modules(%OpenApi{
      servers: [Server.from_endpoint(Endpoint)],
      info: %Info{
        title: "#{GoodBaseWeb.Brand.name()} API",
        version: "1.0.0",
        description: """
        ## Authentication

        Every endpoint needs an API key, sent as `Authorization: Bearer <key>`.

        A key belongs to one user's membership in one account, and acts as
        that user in that account. To reach another account, use a key
        created there.

        Each operation lists what it needs under `x-access`:

        - `scope`: the key must hold it. `api:read` and `api:write` are
          separate; a key may hold either or both. A key without the scope
          gets 403 with `WWW-Authenticate: Bearer error="insufficient_scope"`.
        - `permission`: the user's roles in the account must grant it. With no
          `permission`, any member who may use the API can call it. A user
          without it gets 403.
        """
      },
      paths: routes() |> Paths.from_routes() |> put_access(),
      components: %Components{
        securitySchemes: %{
          "bearerAuth" => %SecurityScheme{
            type: "http",
            scheme: "bearer",
            bearerFormat: "API key",
            description:
              "An API key. Calls here need `api:read` or `api:write`; its `mcp:*` scopes are for the account's MCP endpoint."
          }
        }
      },
      security: [%{"bearerAuth" => []}]
    })
  end

  # Upstream routes, then the user app's. A user route with the same verb and
  # path as an upstream one never runs (the upstream router matches first), so
  # it is left out. One `from_routes/1` call keeps operation ids unique across
  # both.
  defp routes do
    upstream = Router.__routes__()
    taken = MapSet.new(upstream, &{&1.verb, &1.path})

    upstream ++ Enum.reject(ApiRouter.routes(), &MapSet.member?(taken, {&1.verb, &1.path}))
  end

  # Adds each operation's access rule as `x-access`, so the spec says what a
  # key and a user need for it.
  defp put_access(paths) do
    Map.new(paths, fn {path, item} ->
      {path,
       Enum.reduce(Map.from_struct(item), item, fn
         {verb, %Operation{} = operation}, item ->
           Map.put(item, verb, with_access(operation, rule_for(path, verb)))

         _other, item ->
           item
       end)}
    end)
  end

  defp with_access(operation, nil), do: operation

  defp with_access(operation, rule) do
    access =
      %{"scope" => rule.scope, "permission" => rule.permission}
      |> maybe_put_superadmin(rule)

    %{operation | extensions: Map.put(operation.extensions || %{}, "x-access", access)}
  end

  defp maybe_put_superadmin(access, %{superadmin: true}), do: Map.put(access, "superadmin", true)
  defp maybe_put_superadmin(access, _rule), do: access

  defp rule_for(path, verb) do
    Enum.find_value(routes(), fn route ->
      if route.verb == verb and open_api_path(route.path) == path,
        do: ApiAccess.rule(route.plug, route.plug_opts)
    end)
  end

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
