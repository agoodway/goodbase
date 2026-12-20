defmodule GoodBaseWeb.Webhooks.Inbound.Api.AccountGrantController do
  @moduledoc """
  Service account grants of account inbound action endpoints. A grant decides
  which service account an endpoint's events run as; rebinding affects only
  new events, and revoking a grant stops every event accepted under it.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Webhooks.Inbound
  alias GoodBaseWeb.Schemas.{ErrorResponse, ValidationErrorResponse}
  alias GoodBaseWeb.Webhooks.Inbound.Api.JSON

  alias GoodBaseWeb.Webhooks.Inbound.Schemas.{
    InboundWebhookGrantListResponse,
    InboundWebhookGrantResponse
  }

  alias OpenApiSpex.Schema

  action_fallback GoodBaseWeb.Webhooks.Api.FallbackController

  tags(["Inbound Webhooks"])

  access(:index, scope: :read, permission: "inbound_webhooks:view", service_account: false)
  access(:create, scope: :write, permission: "inbound_webhooks:manage", service_account: false)
  access(:revoke, scope: :write, permission: "inbound_webhooks:manage", service_account: false)

  @endpoint_id [
    endpoint_id: [in: :path, type: :string, required: true, description: "Inbound endpoint id"]
  ]
  @unauthorized {"Missing or invalid credential", "application/json", ErrorResponse}
  @forbidden {"Missing scope or permission", "application/json", ErrorResponse}
  @not_found {"No such endpoint or grant in this account", "application/json", ErrorResponse}
  @invalid {"Invalid fields", "application/json", ValidationErrorResponse}

  operation(:index,
    summary: "List an inbound endpoint's service account grants",
    description: "Current and earlier grants, newest first. Also needs `service_accounts:view`.",
    parameters: @endpoint_id,
    responses: [
      ok: {"Grants", "application/json", InboundWebhookGrantListResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found
    ]
  )

  operation(:create,
    summary: "Bind an inbound action endpoint to a service account",
    description:
      "Creates a fresh grant and makes it current for new events. Earlier grants keep " <>
        "running the events accepted under them. Needs `service_accounts:view`, " <>
        "`service_accounts:delegate` and every permission the action declares. Does not " <>
        "enable the endpoint.",
    parameters: @endpoint_id,
    request_body:
      {"Service account", "application/json",
       %Schema{
         type: :object,
         required: [:service_account_id],
         properties: %{service_account_id: %Schema{type: :string, format: :uuid}}
       }},
    responses: [
      created: {"Grant", "application/json", InboundWebhookGrantResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found,
      conflict: {"Endpoint is not an action", "application/json", ErrorResponse},
      unprocessable_entity: @invalid
    ]
  )

  operation(:revoke,
    summary: "Revoke an inbound action grant",
    description:
      "Permanently stops every attempt and replay under this grant. Revoking the current " <>
        "grant also turns the endpoint off until a fresh binding and an explicit enable. " <>
        "Needs `service_accounts:delegate`. Revoking a revoked grant changes nothing.",
    parameters:
      @endpoint_id ++
        [grant_id: [in: :path, type: :string, required: true, description: "Grant id"]],
    request_body:
      {"Reason", "application/json",
       %Schema{
         type: :object,
         required: [:reason],
         properties: %{reason: %Schema{type: :string, maxLength: 500}}
       }},
    responses: [
      ok: {"Grant", "application/json", InboundWebhookGrantResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found,
      unprocessable_entity: @invalid
    ]
  )

  @doc "Lists an endpoint's grants."
  def index(conn, %{"endpoint_id" => endpoint_id}) do
    with {:ok, grants} <- Inbound.list_account_grants(conn.assigns.current_scope, endpoint_id) do
      json(conn, %{data: Enum.map(grants, &JSON.grant/1)})
    end
  end

  @doc "Binds an endpoint to a service account with a fresh grant."
  def create(conn, %{"endpoint_id" => endpoint_id} = params) do
    with {:ok, grant} <-
           Inbound.bind_account_endpoint(
             conn.assigns.current_scope,
             endpoint_id,
             params["service_account_id"]
           ) do
      conn |> put_status(:created) |> json(%{data: JSON.grant(grant)})
    end
  end

  @doc "Revokes one grant."
  def revoke(conn, %{"endpoint_id" => endpoint_id, "grant_id" => grant_id} = params) do
    with {:ok, grant} <-
           Inbound.revoke_account_grant(
             conn.assigns.current_scope,
             endpoint_id,
             grant_id,
             params["reason"]
           ) do
      json(conn, %{data: JSON.grant(grant)})
    end
  end
end
