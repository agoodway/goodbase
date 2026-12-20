defmodule GoodBaseWeb.Webhooks.Inbound.Api.HandlerController do
  @moduledoc "Registered inbound webhook handlers (superadmin only)."
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Webhooks.Inbound
  alias GoodBaseWeb.Schemas.ErrorResponse
  alias GoodBaseWeb.Webhooks.Inbound.Api.JSON
  alias GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookHandlerListResponse

  action_fallback GoodBaseWeb.Webhooks.Api.FallbackController

  tags(["Inbound Webhooks"])

  access(:index, scope: :read, superadmin: true)

  operation(:index,
    summary: "List inbound webhook handlers",
    description:
      "Every registered `GoodBase.Webhooks.Inbound.Handler` module and its verifier mode.",
    responses: [
      ok: {"Handlers", "application/json", InboundWebhookHandlerListResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden: {"Superadmin and api:read required", "application/json", ErrorResponse}
    ]
  )

  @doc "Lists registered inbound handlers."
  def index(conn, _params) do
    with {:ok, handlers} <- Inbound.list_handlers(conn.assigns.current_scope) do
      json(conn, %{data: Enum.map(handlers, &JSON.handler/1)})
    end
  end
end
