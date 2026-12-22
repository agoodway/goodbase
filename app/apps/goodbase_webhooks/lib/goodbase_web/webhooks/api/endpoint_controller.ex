defmodule GoodBaseWeb.Webhooks.Api.EndpointController do
  @moduledoc "The key's account's webhook endpoints, and test sends to one."
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Webhooks
  alias GoodBaseWeb.Schemas.{ErrorResponse, ValidationErrorResponse}
  alias GoodBaseWeb.Webhooks.Api.JSON

  alias GoodBaseWeb.Webhooks.Schemas.{
    WebhookDelivery,
    WebhookEndpointCreatedResponse,
    WebhookEndpointListResponse,
    WebhookEndpointRequest,
    WebhookEndpointResponse,
    WebhookEndpointUpdateRequest,
    WebhookTestRequest
  }

  action_fallback GoodBaseWeb.Webhooks.Api.FallbackController

  tags(["Webhooks"])

  access(:index, scope: :read, permission: "webhooks:view", cross_account: true)
  access(:show, scope: :read, permission: "webhooks:view", cross_account: true)
  access(:create, scope: :write, permission: "webhooks:manage", cross_account: true)
  access(:update, scope: :write, permission: "webhooks:manage", cross_account: true)
  access(:delete, scope: :write, permission: "webhooks:manage", cross_account: true)
  access(:test, scope: :write, permission: "webhooks:manage", cross_account: true)

  @id [id: [in: :path, type: :string, required: true, description: "Endpoint id"]]
  @unauthorized {"Missing or invalid credential", "application/json", ErrorResponse}
  @forbidden {"Missing scope or permission", "application/json", ErrorResponse}
  @not_found {"No such endpoint in this account", "application/json", ErrorResponse}

  operation(:index,
    summary: "List webhook endpoints",
    description: "The account's endpoints, oldest first, without their secrets.",
    responses: [
      ok: {"Endpoints", "application/json", WebhookEndpointListResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden
    ]
  )

  operation(:show,
    summary: "Get a webhook endpoint",
    parameters: @id,
    responses: [
      ok: {"Endpoint", "application/json", WebhookEndpointResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found
    ]
  )

  operation(:create,
    summary: "Create a webhook endpoint",
    description:
      "The response holds the endpoint's signing secret once. The URL must be public https.",
    request_body: {"Endpoint", "application/json", WebhookEndpointRequest},
    responses: [
      created: {"Endpoint and secret", "application/json", WebhookEndpointCreatedResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      unprocessable_entity: {"Invalid fields", "application/json", ValidationErrorResponse}
    ]
  )

  operation(:update,
    summary: "Change a webhook endpoint",
    description:
      "Changes the given fields. `enabled: true` turns the endpoint on and sends its pending deliveries.",
    parameters: @id,
    request_body: {"Changes", "application/json", WebhookEndpointUpdateRequest},
    responses: [
      ok: {"Endpoint", "application/json", WebhookEndpointResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found,
      unprocessable_entity: {"Invalid fields", "application/json", ValidationErrorResponse}
    ]
  )

  operation(:delete,
    summary: "Delete a webhook endpoint",
    description: "Deletes the endpoint with its deliveries.",
    parameters: @id,
    responses: [
      no_content: "Deleted",
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found
    ]
  )

  operation(:test,
    summary: "Send a test event",
    description:
      "Queues the type's example data to this endpoint. Poll the delivery for the result.",
    parameters: @id,
    request_body: {"Event type", "application/json", WebhookTestRequest},
    responses: [
      accepted: {"The queued delivery", "application/json", WebhookDelivery},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found,
      conflict: {"The endpoint is off", "application/json", ErrorResponse},
      unprocessable_entity: {"Unknown event type", "application/json", ValidationErrorResponse}
    ]
  )

  @doc "Lists endpoints."
  def index(conn, _params) do
    with {:ok, endpoints} <- Webhooks.list_endpoints(conn.assigns.current_scope) do
      json(conn, %{data: Enum.map(endpoints, &JSON.endpoint/1)})
    end
  end

  @doc "Shows an endpoint."
  def show(conn, %{"id" => id}) do
    with {:ok, endpoint} <- Webhooks.get_endpoint(conn.assigns.current_scope, id) do
      json(conn, %{data: JSON.endpoint(endpoint)})
    end
  end

  @doc "Creates an endpoint."
  def create(conn, params) do
    attrs = Map.take(params, ["url", "description", "event_types", "auth_header", "auth_value"])

    with {:ok, endpoint} <- Webhooks.create_endpoint(conn.assigns.current_scope, attrs) do
      conn |> put_status(:created) |> json(%{data: JSON.created_endpoint(endpoint)})
    end
  end

  @doc "Changes an endpoint."
  def update(conn, %{"id" => id} = params) do
    attrs =
      Map.take(params, [
        "url",
        "description",
        "event_types",
        "enabled",
        "auth_header",
        "auth_value"
      ])

    with :ok <- check_enabled(attrs),
         {:ok, endpoint} <- Webhooks.update_endpoint(conn.assigns.current_scope, id, attrs) do
      json(conn, %{data: JSON.endpoint(endpoint)})
    end
  end

  defp check_enabled(%{"enabled" => value}) when not is_boolean(value),
    do: {:error, {:invalid, :enabled}}

  defp check_enabled(_attrs), do: :ok

  @doc "Deletes an endpoint."
  def delete(conn, %{"id" => id}) do
    with {:ok, _endpoint} <- Webhooks.delete_endpoint(conn.assigns.current_scope, id) do
      send_resp(conn, :no_content, "")
    end
  end

  @doc "Queues a test send."
  def test(conn, %{"id" => id} = params) do
    with {:ok, type} <- type(params),
         {:ok, delivery} <- Webhooks.send_test(conn.assigns.current_scope, id, type) do
      conn |> put_status(:accepted) |> json(JSON.delivery(delivery))
    end
  end

  defp type(%{"type" => type}) when is_binary(type), do: {:ok, type}
  defp type(_params), do: {:error, {:invalid, :type}}
end
