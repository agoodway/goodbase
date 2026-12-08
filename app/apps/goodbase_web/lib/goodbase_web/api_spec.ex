defmodule GoodBaseWeb.ApiSpec do
  @moduledoc """
  The OpenAPI specification of the API, built from the router and the
  operations declared in the API controllers.

  Served as JSON at `/api/v1/openapi` and browsable at `/api/v1/docs`.
  """
  alias GoodBaseWeb.{Endpoint, Router}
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
      paths: Paths.from_router(Router),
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
end
