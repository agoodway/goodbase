defmodule GoodBaseWeb.Api.V1.NotificationKindController do
  @moduledoc """
  The notification kind catalog, with whether the caller may receive each.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Notifications.Catalog
  alias GoodBaseWeb.Schemas.{ErrorResponse, NotificationKindListResponse}

  action_fallback GoodBaseWeb.FallbackController

  tags(["Notifications"])

  access(:index, scope: :read, permission: nil)

  operation(:index,
    summary: "List notification kinds",
    "x-goodbase": %{kind: "query", resource: "notification_kinds", cache: %{persist: true}},
    description:
      "Every kind of notification, its default deliveries, and whether you may receive it.",
    responses: [
      ok: {"Kinds", "application/json", NotificationKindListResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse}
    ]
  )

  @doc "Lists the notification kinds."
  def index(conn, _params) do
    permissions = conn.assigns.current_scope.permissions

    data =
      for {source, kinds} <- Catalog.grouped(), kind <- kinds do
        %{
          name: kind.name,
          label: kind.label,
          description: kind.description,
          source: source.name(),
          permission: kind.permission,
          defaults: kind.defaults,
          allowed: kind.permission == nil or kind.permission in permissions
        }
      end

    json(conn, %{data: data})
  end
end
