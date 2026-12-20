defmodule GoodBaseWeb.Schemas.SocketTokenResponse do
  @moduledoc """
  The response of `POST /api/v1/socket_token`: a short-lived Phoenix.Token for
  authenticating a `GoodBaseWeb.ApiSocket` WebSocket connection.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "SocketTokenResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [:token, :expires_in],
        properties: %{
          token: %Schema{
            type: :string,
            description: "Signed Phoenix.Token to pass as `params.token` to `/api/v1/socket`"
          },
          expires_in: %Schema{
            type: :integer,
            description: "Token lifetime in seconds (60)"
          }
        }
      }
    }
  })
end
