defmodule GoodBaseWeb.Schemas.ServiceAccountCredentialCreatedResponse do
  @moduledoc """
  A new credential with its secret, which is shown only here: the token of an
  API key, or the client id and secret of an OAuth client.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "ServiceAccountCredentialCreatedResponse",
    type: :object,
    required: [:data],
    properties: %{
      data: %Schema{
        type: :object,
        required: [:credential],
        description:
          "An API key comes with `token`, an OAuth client with `client_id` and `client_secret`.",
        properties: %{
          credential: GoodBaseWeb.Schemas.ServiceAccountCredential,
          token: %Schema{
            type: :string,
            description:
              "The API key; only for kind `api_key`. Store it now: it cannot be read again."
          },
          client_id: %Schema{
            type: :string,
            format: :uuid,
            description:
              "The credential's `oauth_client_id`, which is not secret; only for kind " <>
                "`oauth_client`"
          },
          client_secret: %Schema{
            type: :string,
            description:
              "The client's secret; only for kind `oauth_client`. Store it now: it cannot " <>
                "be read again."
          }
        }
      }
    }
  })
end
