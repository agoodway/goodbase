defmodule GoodBaseWeb.ApiSpec do
  @moduledoc """
  The OpenAPI specification of the whole API, built from the operations
  declared in the API controllers: upstream's routes in `GoodBaseWeb.Router`
  and a user app's routes in the router `GoodBaseWeb.ApiRouter` names.

  Served as JSON at `/api/v1/openapi` and browsable at `/api/v1/docs`.
  `just cli spec` writes the same document from this module.
  """
  alias GoodBaseWeb.{ApiRouter, Endpoint, Router}
  alias OpenApiSpex.{Components, Info, OpenApi, Paths, SecurityScheme, Server}

  @behaviour OpenApi

  @impl OpenApi
  def spec do
    OpenApiSpex.resolve_schema_modules(%OpenApi{
      servers: [Server.from_endpoint(Endpoint)],
      info: %Info{
        title: "GoodBase API",
        version: "1.0.0",
        description: """
        ## Authentication

        Every endpoint needs an API key, sent as `Authorization: Bearer <key>`.

        - **Public keys** (`pk_...`) read.
        - **Private keys** (`sk_...`) read and write.

        A key belongs to one user's membership in one account, and acts as
        that user in that account. To reach another account, use a key
        created there.
        """
      },
      paths: Paths.from_routes(routes()),
      components: %Components{
        securitySchemes: %{
          "bearerAuth" => %SecurityScheme{
            type: "http",
            scheme: "bearer",
            bearerFormat: "API key",
            description: "An API key: `pk_...` (read) or `sk_...` (read and write)."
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
end
