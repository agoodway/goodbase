defmodule GoodBaseWeb.Schemas.AdminUser do
  @moduledoc """
  A user of the installation, as an admin API key sees them.
  """
  alias OpenApiSpex.Schema

  require OpenApiSpex

  @properties %{
    id: %Schema{type: :string, format: :uuid},
    email: %Schema{type: :string},
    superadmin: %Schema{type: :boolean},
    confirmed: %Schema{type: :boolean, description: "Whether the user confirmed their email"},
    confirmed_at: %Schema{type: :string, format: :"date-time", nullable: true},
    account_count: %Schema{type: :integer, minimum: 0},
    inserted_at: %Schema{type: :string, format: :"date-time"},
    updated_at: %Schema{type: :string, format: :"date-time"}
  }

  @doc "The properties that a list row and a single user share."
  @spec properties() :: %{atom() => Schema.t()}
  def properties, do: @properties

  OpenApiSpex.schema(%{
    title: "AdminUser",
    type: :object,
    required: Enum.sort(Map.keys(@properties)),
    properties: @properties
  })
end
