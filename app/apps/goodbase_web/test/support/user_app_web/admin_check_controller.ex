defmodule UserAppWeb.Api.AdminCheckController do
  @moduledoc false
  use GoodBaseWeb, :controller
  use GoodBaseWeb.ApiAccess
  use OpenApiSpex.ControllerSpecs

  access(:index, scope: :read, superadmin: true)
  access(:create, scope: :write, superadmin: true)

  operation(:index,
    summary: "Superadmin check",
    responses: [ok: {"OK", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def index(conn, _params), do: json(conn, %{ok: true})

  operation(:create,
    summary: "Superadmin write check",
    responses: [ok: {"OK", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def create(conn, _params), do: json(conn, %{created: true})
end
