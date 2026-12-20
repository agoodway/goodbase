defmodule GoodBaseWeb.Webhooks.Inbound.Api.AccountEventController do
  @moduledoc "Account-scoped inbound webhook events and replay."
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Webhooks.Inbound
  alias GoodBaseWeb.Schemas.{ErrorResponse, ValidationErrorResponse}
  alias GoodBaseWeb.Webhooks.Inbound.Api.JSON

  alias GoodBaseWeb.Webhooks.Inbound.Schemas.{
    InboundWebhookEvent,
    InboundWebhookEventListResponse,
    InboundWebhookEventResponse
  }

  action_fallback GoodBaseWeb.Webhooks.Api.FallbackController

  tags(["Inbound Webhooks"])

  access(:index, scope: :read, permission: "inbound_webhooks:view", service_account: false)
  access(:show, scope: :read, permission: "inbound_webhooks:view", service_account: false)
  access(:replay, scope: :write, permission: "inbound_webhooks:manage", service_account: false)

  @statuses ~w(pending processed ignored failed)
  @id [id: [in: :path, type: :string, required: true, description: "Inbound event id"]]
  @unauthorized {"Missing or invalid credential", "application/json", ErrorResponse}
  @forbidden {"Missing scope or permission", "application/json", ErrorResponse}
  @not_found {"No such inbound event in this account", "application/json", ErrorResponse}

  operation(:index,
    summary: "List account inbound webhook events",
    description: "The account's received inbound events, newest first.",
    parameters: [
      endpoint_id: [in: :query, type: :string, description: "Only events for this endpoint"],
      status: [
        in: :query,
        type: :string,
        description: "`pending`, `processed`, `ignored`, or `failed`"
      ],
      event_type: [in: :query, type: :string, description: "Exact event type match"],
      since: [in: :query, type: :string, description: "Received at or after this ISO 8601 time"],
      limit: [in: :query, type: :integer, description: "1 to 100, default 50"],
      after: [in: :query, type: :string, description: "The `next_after` of the previous page"]
    ],
    responses: [
      ok: {"Events", "application/json", InboundWebhookEventListResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      unprocessable_entity: {"Invalid filter", "application/json", ValidationErrorResponse}
    ]
  )

  operation(:show,
    summary: "Get an account inbound webhook event",
    description:
      "Returns the event with its raw body, sanitized headers, and processing attempts.",
    parameters: @id,
    responses: [
      ok: {"Event", "application/json", InboundWebhookEventResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found
    ]
  )

  operation(:replay,
    summary: "Replay an account inbound webhook event",
    description: "Queues a manual processing attempt for this event.",
    parameters: @id,
    responses: [
      accepted: {"The event", "application/json", InboundWebhookEvent},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found,
      conflict: {"Handler is no longer eligible", "application/json", ErrorResponse}
    ]
  )

  @doc "Lists account inbound events."
  def index(conn, params) do
    with {:ok, opts} <- list_opts(params),
         {:ok, %{events: events, next_after: next_after}} <-
           Inbound.list_account_events(conn.assigns.current_scope, opts) do
      json(conn, %{data: JSON.events(events), next_after: next_after})
    end
  end

  @doc "Shows one account inbound event with attempts."
  def show(conn, %{"id" => id}) do
    with {:ok, event} <- Inbound.get_account_event(conn.assigns.current_scope, id) do
      json(conn, %{data: JSON.event_detail(event)})
    end
  end

  @doc "Queues a manual replay for an account inbound event."
  def replay(conn, %{"id" => id}) do
    with {:ok, event} <- Inbound.replay_account_event(conn.assigns.current_scope, id) do
      conn |> put_status(:accepted) |> json(JSON.event(event))
    end
  end

  defp list_opts(params) do
    with {:ok, limit} <- parse_limit(params["limit"]),
         {:ok, status} <- parse_status(params["status"]),
         {:ok, since} <- parse_since(params["since"]),
         :ok <- check_string(params, "endpoint_id"),
         :ok <- check_string(params, "event_type"),
         :ok <- check_string(params, "after") do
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

  defp parse_limit(nil), do: {:ok, 50}

  defp parse_limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n in 1..100 -> {:ok, n}
      _ -> {:error, {:invalid, :limit}}
    end
  end

  defp parse_limit(_value), do: {:error, {:invalid, :limit}}

  defp parse_status(nil), do: {:ok, nil}
  defp parse_status(value) when value in @statuses, do: {:ok, String.to_existing_atom(value)}
  defp parse_status(_value), do: {:error, {:invalid, :status}}

  defp parse_since(nil), do: {:ok, nil}

  defp parse_since(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _offset} -> {:ok, time}
      {:error, _} -> {:error, {:invalid, :since}}
    end
  end

  defp parse_since(_value), do: {:error, {:invalid, :since}}

  defp check_string(params, key) do
    case params[key] do
      nil -> :ok
      value when is_binary(value) -> :ok
      _ -> {:error, {:invalid, String.to_existing_atom(key)}}
    end
  end
end
