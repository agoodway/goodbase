defmodule GoodBaseWeb.Webhooks.Api.DeliveryController do
  @moduledoc "The key's account's webhook deliveries, and redelivery."
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Webhooks
  alias GoodBaseWeb.Schemas.{ErrorResponse, ValidationErrorResponse}
  alias GoodBaseWeb.Webhooks.Api.JSON

  alias GoodBaseWeb.Webhooks.Schemas.{
    WebhookDelivery,
    WebhookDeliveryListResponse,
    WebhookDeliveryResponse
  }

  action_fallback GoodBaseWeb.Webhooks.Api.FallbackController

  tags(["Webhooks"])

  access(:index, scope: :read, permission: "webhooks:view")
  access(:show, scope: :read, permission: "webhooks:view")
  access(:redeliver, scope: :write, permission: "webhooks:manage")

  @statuses ~w(pending succeeded failed)
  @id [id: [in: :path, type: :string, required: true, description: "Delivery id"]]
  @unauthorized {"Missing or invalid API key", "application/json", ErrorResponse}
  @forbidden {"Missing scope or permission", "application/json", ErrorResponse}
  @not_found {"No such delivery in this account", "application/json", ErrorResponse}

  operation(:index,
    summary: "List webhook deliveries",
    description: "The account's deliveries, newest first.",
    parameters: [
      endpoint_id: [in: :query, type: :string, description: "Only this endpoint's"],
      status: [in: :query, type: :string, description: "`pending`, `succeeded` or `failed`"],
      event_type: [in: :query, type: :string, description: "Only this event type"],
      since: [in: :query, type: :string, description: "Created at or after this ISO 8601 time"],
      limit: [in: :query, type: :integer, description: "1 to 100, default 50"],
      after: [in: :query, type: :string, description: "The `next_after` of the previous page"]
    ],
    responses: [
      ok: {"Deliveries", "application/json", WebhookDeliveryListResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      unprocessable_entity: {"A malformed parameter", "application/json", ValidationErrorResponse}
    ]
  )

  operation(:show,
    summary: "Get a webhook delivery",
    description:
      "The delivery with its event body and every attempt. Response bodies are untrusted text from the receiver.",
    parameters: @id,
    responses: [
      ok: {"Delivery", "application/json", WebhookDeliveryResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found
    ]
  )

  operation(:redeliver,
    summary: "Redeliver a webhook",
    description:
      "Queues one more attempt now. It does not count toward the scheduled attempts. Poll the delivery for the result.",
    parameters: @id,
    responses: [
      accepted: {"The delivery", "application/json", WebhookDelivery},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found,
      conflict: {"The endpoint is off", "application/json", ErrorResponse}
    ]
  )

  @doc "Lists deliveries."
  def index(conn, params) do
    with {:ok, opts} <- list_opts(params),
         {:ok, deliveries} <- Webhooks.list_deliveries(conn.assigns.current_scope, opts) do
      next_after = if length(deliveries) == opts[:limit], do: List.last(deliveries).id
      json(conn, %{data: Enum.map(deliveries, &JSON.delivery/1), next_after: next_after})
    end
  end

  @doc "Shows a delivery."
  def show(conn, %{"id" => id}) do
    with {:ok, delivery} <- Webhooks.get_delivery(conn.assigns.current_scope, id) do
      json(conn, %{data: JSON.delivery_detail(delivery)})
    end
  end

  @doc "Queues a redelivery."
  def redeliver(conn, %{"id" => id}) do
    scope = conn.assigns.current_scope

    with {:ok, delivery} <- Webhooks.redeliver(scope, id),
         {:ok, delivery} <- Webhooks.get_delivery(scope, delivery.id) do
      conn |> put_status(:accepted) |> json(JSON.delivery(delivery))
    end
  end

  defp list_opts(params) do
    with {:ok, limit} <- limit(params["limit"]),
         {:ok, status} <- status(params["status"]),
         {:ok, since} <- since(params["since"]),
         :ok <- string(params, "endpoint_id"),
         :ok <- string(params, "event_type"),
         :ok <- string(params, "after") do
      {:ok,
       [
         limit: limit,
         status: status,
         since: since,
         endpoint_id: params["endpoint_id"],
         event_type: params["event_type"],
         after: params["after"]
       ]
       |> Enum.reject(fn {_k, v} -> is_nil(v) end)}
    end
  end

  defp limit(nil), do: {:ok, 50}

  defp limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n in 1..100 -> {:ok, n}
      _ -> {:error, {:invalid, :limit}}
    end
  end

  defp limit(_value), do: {:error, {:invalid, :limit}}

  defp status(nil), do: {:ok, nil}
  defp status(value) when value in @statuses, do: {:ok, String.to_existing_atom(value)}
  defp status(_value), do: {:error, {:invalid, :status}}

  defp since(nil), do: {:ok, nil}

  defp since(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _offset} -> {:ok, time}
      {:error, _} -> {:error, {:invalid, :since}}
    end
  end

  defp since(_value), do: {:error, {:invalid, :since}}

  defp string(params, key) do
    case params[key] do
      nil -> :ok
      value when is_binary(value) -> :ok
      _ -> {:error, {:invalid, String.to_existing_atom(key)}}
    end
  end
end
