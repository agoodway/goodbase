defmodule GoodBaseWeb.Webhooks.Api.EventTypeController do
  @moduledoc "The webhook event types an endpoint can subscribe to."
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBaseWeb.Schemas.ErrorResponse
  alias GoodBaseWeb.Webhooks.Api.JSON
  alias GoodBaseWeb.Webhooks.Schemas.WebhookEventTypeListResponse

  action_fallback GoodBaseWeb.Webhooks.Api.FallbackController

  tags(["Webhooks"])

  access(:index, scope: :read, permission: "webhooks:view", cross_account: true)

  operation(:index,
    summary: "List webhook event types",
    description: "Every type an endpoint can subscribe to, grouped by source, with example data.",
    responses: [
      ok: {"Event types", "application/json", WebhookEventTypeListResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden: {"Missing scope or permission", "application/json", ErrorResponse}
    ]
  )

  @doc "Lists the event types."
  def index(conn, _params), do: json(conn, %{data: JSON.event_types()})
end
