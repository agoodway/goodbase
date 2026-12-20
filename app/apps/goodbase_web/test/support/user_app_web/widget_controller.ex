defmodule UserAppWeb.Api.WidgetController do
  @moduledoc """
  A user app's API controller, following `GoodBaseWeb.Api.V1.MeController`.
  Widgets are not stored: the list is the caller's account, and create echoes
  a valid name back.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBaseWeb.Schemas.ErrorResponse
  alias UserAppWeb.Schemas.{WidgetListResponse, WidgetParams, WidgetResponse}

  action_fallback GoodBaseWeb.FallbackController

  tags(["Widgets"])

  # Upstream permissions stand in for a user app's own: `members:view` is
  # held by Member, `members:invite` only by Admin.
  access(:index, scope: :read, permission: "members:view")
  access(:create, scope: :write, permission: "members:invite")

  operation(:index,
    summary: "List widgets",
    "x-goodbase": %{kind: "query", resource: "widgets"},
    responses: [
      ok: {"The account's widgets", "application/json", WidgetListResponse},
      unauthorized: {"Missing or invalid API key", "application/json", ErrorResponse}
    ]
  )

  @doc """
  Lists the widgets of the key's account.
  """
  def index(conn, _params) do
    account = conn.assigns.current_account
    json(conn, %{data: [%{name: "Widget of #{account.slug}", account_id: account.id}]})
  end

  operation(:create,
    summary: "Create a widget",
    "x-goodbase": %{kind: "mutation", invalidates: ["widgets"]},
    request_body: {"The widget", "application/json", WidgetParams},
    responses: [
      created: {"The widget", "application/json", WidgetResponse},
      forbidden:
        {"A key without api:write, or a user who may not invite", "application/json",
         ErrorResponse}
    ]
  )

  @doc """
  Validates a widget and returns it, or the changeset to the fallback.
  """
  def create(conn, params) do
    changeset =
      {%{}, %{name: :string}}
      |> Ecto.Changeset.cast(params, [:name])
      |> Ecto.Changeset.validate_required([:name])

    with {:ok, widget} <- Ecto.Changeset.apply_action(changeset, :insert) do
      conn
      |> put_status(:created)
      |> json(%{data: %{name: widget.name, account_id: conn.assigns.current_account.id}})
    end
  end
end
