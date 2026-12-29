defmodule GoodBaseWeb.Schemas.AdminSettingsUpdateRequest do
  @moduledoc """
  The body of `PATCH /api/v1/admin/settings`. Send either field or both.

  `config :phoenix, :filter_parameters` names `setting_values`, which keeps
  secrets out of the request log. Rename both together.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AdminSettingsUpdateRequest",
    type: :object,
    properties: %{
      setting_values: %Schema{
        type: :object,
        additionalProperties: true,
        description: "Setting keys and their new values"
      },
      reset: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "Keys of settings to return to config or their default"
      }
    },
    example: %{
      setting_values: %{"debug_log:retention_days" => 14},
      reset: ["debug_log:enabled"]
    }
  })
end
