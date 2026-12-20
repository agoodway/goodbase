defmodule GoodBaseWeb.Webhooks.Inbound.Api.AccountHandlerController do
  @moduledoc "Inbound webhook handlers eligible for account endpoints (`inbound_webhooks:view`)."
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Webhooks.Inbound
  alias GoodBaseWeb.Schemas.ErrorResponse
  alias GoodBaseWeb.Webhooks.Inbound.Api.JSON
  alias GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookHandlerListResponse

  action_fallback GoodBaseWeb.Webhooks.Api.FallbackController

  tags(["Inbound Webhooks"])

  access(:index, scope: :read, permission: "inbound_webhooks:view", service_account: false)

  operation(:index,
    summary: "List account inbound webhook handlers",
    description:
      "Every registered `GoodBase.Webhooks.Inbound.Handler` eligible for account endpoints (`scope: :account` or `:both`).",
    responses: [
      ok: {"Handlers", "application/json", InboundWebhookHandlerListResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden: {"Missing scope or permission", "application/json", ErrorResponse}
    ]
  )

  @doc "Lists account-eligible inbound handlers."
  def index(conn, _params) do
    with {:ok, handlers} <- Inbound.list_account_handlers(conn.assigns.current_scope) do
      json(conn, %{data: Enum.map(handlers, &JSON.handler/1)})
    end
  end
end
