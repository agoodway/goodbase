defmodule GoodBaseWeb.Schemas.AdminSetting do
  @moduledoc """
  An installation-wide setting, as an admin API key sees it.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  @properties %{
    key: %Schema{type: :string, description: "`<source>:<name>`"},
    label: %Schema{type: :string},
    group: %Schema{type: :string, nullable: true},
    description: %Schema{type: :string},
    type: %Schema{
      type: :string,
      enum: ["boolean", "integer", "string", "float", "json", "textarea", "secret"]
    },
    value: %Schema{description: "The value in use, of the setting's type"},
    base_value: %Schema{description: "The value without an override"},
    default: %Schema{description: "The value when neither config nor an override sets one"},
    redacted: %Schema{
      type: :boolean,
      description: "Whether the three values are hidden, each as `[REDACTED]`"
    },
    origin: %Schema{type: :string, enum: ["env", "override", "config", "default"]},
    locked: %Schema{type: :boolean, description: "Whether the environment sets it"},
    env: %Schema{
      type: :string,
      nullable: true,
      description: "The environment variable that locks the setting when set"
    },
    min: %Schema{type: :number, nullable: true},
    max: %Schema{type: :number, nullable: true},
    max_length: %Schema{type: :integer, nullable: true},
    options: %Schema{
      type: :array,
      items: %Schema{type: :string},
      nullable: true,
      description: "The allowed values, when only some are"
    }
  }

  OpenApiSpex.schema(%{
    title: "AdminSetting",
    type: :object,
    required: Enum.sort(Map.keys(@properties)),
    properties: @properties
  })
end
