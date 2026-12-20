defmodule GoodBaseWeb.Webhooks.Inbound.Api.AccountEndpointController do
  @moduledoc "Account-scoped inbound webhook endpoints."
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Webhooks.Inbound
  alias GoodBaseWeb.Schemas.{ErrorResponse, ValidationErrorResponse}
  alias GoodBaseWeb.Webhooks.Inbound.Api.JSON

  alias GoodBaseWeb.Webhooks.Inbound.Schemas.{
    InboundWebhookEndpointCreatedResponse,
    InboundWebhookEndpointListResponse,
    InboundWebhookEndpointRequest,
    InboundWebhookEndpointResponse,
    InboundWebhookEndpointUpdateRequest
  }

  action_fallback GoodBaseWeb.Webhooks.Api.FallbackController

  tags(["Inbound Webhooks"])

  access(:index, scope: :read, permission: "inbound_webhooks:view", service_account: false)
  access(:show, scope: :read, permission: "inbound_webhooks:view", service_account: false)
  access(:create, scope: :write, permission: "inbound_webhooks:manage", service_account: false)
  access(:update, scope: :write, permission: "inbound_webhooks:manage", service_account: false)
  access(:delete, scope: :write, permission: "inbound_webhooks:manage", service_account: false)

  @id [id: [in: :path, type: :string, required: true, description: "Inbound endpoint id"]]
  @unauthorized {"Missing or invalid credential", "application/json", ErrorResponse}
  @forbidden {"Missing scope or permission", "application/json", ErrorResponse}
  @not_found {"No such inbound endpoint in this account", "application/json", ErrorResponse}

  operation(:index,
    summary: "List account inbound webhook endpoints",
    description: "The account's inbound webhook endpoints, newest first, without secrets.",
    responses: [
      ok: {"Endpoints", "application/json", InboundWebhookEndpointListResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden
    ]
  )

  operation(:show,
    summary: "Get an account inbound webhook endpoint",
    parameters: @id,
    responses: [
      ok: {"Endpoint", "application/json", InboundWebhookEndpointResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found
    ]
  )

  operation(:create,
    summary: "Create an account inbound webhook endpoint",
    description:
      "Creates an account-owned endpoint with an opaque `/webhooks/in/whin_...` URL for an " <>
        "account-eligible handler. Pass `secret` to use a provider-issued secret, or omit it " <>
        "to generate one. The secret is returned once here.",
    request_body: {"Endpoint", "application/json", InboundWebhookEndpointRequest},
    responses: [
      created: {"Endpoint and secret", "application/json", InboundWebhookEndpointCreatedResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      unprocessable_entity: {"Invalid fields", "application/json", ValidationErrorResponse}
    ]
  )

  operation(:update,
    summary: "Update an account inbound webhook endpoint",
    parameters: @id,
    request_body: {"Changes", "application/json", InboundWebhookEndpointUpdateRequest},
    responses: [
      ok: {"Endpoint", "application/json", InboundWebhookEndpointResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found,
      conflict:
        {"Endpoint needs an active service account grant before it can be turned on",
         "application/json", ErrorResponse},
      unprocessable_entity: {"Invalid fields", "application/json", ValidationErrorResponse}
    ]
  )

  operation(:delete,
    summary: "Delete an account inbound webhook endpoint",
    description: "Deletes the endpoint and its received events and attempts.",
    parameters: @id,
    responses: [
      no_content: "Deleted",
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found
    ]
  )

  @doc "Lists the account's inbound endpoints."
  def index(conn, _params) do
    with {:ok, endpoints} <- Inbound.list_account_endpoints(conn.assigns.current_scope) do
      json(conn, %{data: JSON.endpoints(endpoints)})
    end
  end

  @doc "Shows one of the account's inbound endpoints."
  def show(conn, %{"id" => id}) do
    with {:ok, endpoint} <- Inbound.get_account_endpoint(conn.assigns.current_scope, id) do
      json(conn, %{data: JSON.endpoint(endpoint)})
    end
  end

  @doc "Creates an account inbound endpoint."
  def create(conn, params) do
    attrs =
      Map.take(params, [
        "plugin_id",
        "plugin_activation",
        "plugin_contract_id",
        "plugin_generation",
        "plugin_capability",
        "name",
        "description",
        "handler",
        "auth_type",
        "auth_config",
        "secret",
        "service_account_id"
      ])

    with {:ok, endpoint} <- Inbound.create_account_endpoint(conn.assigns.current_scope, attrs) do
      conn |> put_status(:created) |> json(%{data: JSON.created_endpoint(endpoint)})
    end
  end

  @doc "Updates an account inbound endpoint."
  def update(conn, %{"id" => id} = params) do
    attrs =
      Map.take(params, [
        "plugin_id",
        "plugin_activation",
        "plugin_contract_id",
        "plugin_generation",
        "plugin_capability",
        "name",
        "description",
        "enabled",
        "auth_type",
        "auth_config"
      ])

    with :ok <- check_enabled(attrs),
         {:ok, endpoint} <-
           Inbound.update_account_endpoint(conn.assigns.current_scope, id, attrs) do
      json(conn, %{data: JSON.endpoint(endpoint)})
    end
  end

  defp check_enabled(%{"enabled" => value}) when not is_boolean(value),
    do: {:error, {:invalid, :enabled}}

  defp check_enabled(_attrs), do: :ok

  @doc "Deletes an account inbound endpoint."
  def delete(conn, %{"id" => id}) do
    with {:ok, _endpoint} <- Inbound.delete_account_endpoint(conn.assigns.current_scope, id) do
      send_resp(conn, :no_content, "")
    end
  end
end
