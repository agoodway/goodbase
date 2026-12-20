defmodule GoodBaseWeb.Schemas.Notification do
  @moduledoc """
  One notification in the caller's inbox.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "Notification",
    type: :object,
    required: [:id, :kind, :kind_label, :title, :read_at, :inserted_at],
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      kind: %Schema{type: :string, description: "The kind's name, such as `members:added`"},
      kind_label: %Schema{type: :string},
      title: %Schema{type: :string},
      body: %Schema{type: :string, nullable: true},
      path: %Schema{
        type: :string,
        nullable: true,
        description: "Where the notification links to, as an absolute URL"
      },
      subject: %Schema{
        type: :object,
        nullable: true,
        required: [:type, :id],
        properties: %{type: %Schema{type: :string}, id: %Schema{type: :string}}
      },
      actor_user_id: %Schema{type: :string, format: :uuid, nullable: true},
      read_at: %Schema{type: :string, format: :"date-time", nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end
