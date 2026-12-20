defmodule GoodBaseWeb.Schemas.PushDeviceRequest do
  @moduledoc "An APNs device token. The server supplies the topic and environment."
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "PushDeviceRequest",
    type: :object,
    required: [:token],
    properties: %{
      token: %Schema{
        type: :string,
        description: "Hex-encoded APNs token, without spaces or separators",
        pattern: "^([0-9a-fA-F]{2}){16,512}$",
        writeOnly: true
      }
    }
  })
end
