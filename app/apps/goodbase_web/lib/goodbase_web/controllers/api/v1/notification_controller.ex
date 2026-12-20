defmodule GoodBaseWeb.Api.V1.NotificationController do
  @moduledoc """
  The caller's notification inbox in the account: list and mark read.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Notifications

  alias GoodBaseWeb.Schemas.{
    ErrorResponse,
    NotificationListResponse,
    NotificationReadRequest,
    NotificationReadResponse,
    ValidationErrorResponse
  }

  action_fallback GoodBaseWeb.FallbackController

  tags(["Notifications"])

  access(:index, scope: :read, permission: nil)
  access(:read, scope: :write, permission: nil)

  operation(:index,
    summary: "List your notifications",
    description: "Your in-app notifications in the account, newest first.",
    "x-goodbase": %{
      kind: "query",
      resource: "notifications",
      cache: %{persist: true, stale_seconds: 30},
      pagination: %{type: "cursor", parameter: "after", next: "next_after"}
    },
    parameters: [
      unread: [in: :query, type: :boolean, description: "Only unread notifications"],
      kind: [in: :query, type: :string, description: "Only this kind, such as `members:added`"],
      limit: [in: :query, type: :integer, description: "1 to 500, default 100"],
      after: [
        in: :query,
        type: :string,
        description: "The `next_after` of the previous page"
      ]
    ],
    responses: [
      ok: {"Notifications", "application/json", NotificationListResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      not_found: {"`after` is not in your inbox", "application/json", ErrorResponse},
      unprocessable_entity: {"A malformed parameter", "application/json", ValidationErrorResponse}
    ]
  )

  operation(:read,
    summary: "Mark notifications read",
    description: "Marks the given notifications, or all of them, read. Other ids are ignored.",
    "x-goodbase": %{kind: "mutation", invalidates: ["notifications"]},
    request_body: {"Which notifications", "application/json", NotificationReadRequest},
    responses: [
      ok: {"How many were marked", "application/json", NotificationReadResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      unprocessable_entity:
        {"Neither or both of ids and all", "application/json", ValidationErrorResponse}
    ]
  )

  @doc "Lists the caller's notifications."
  def index(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, opts} <- list_opts(params),
         {:ok, items} <- Notifications.list_notifications(scope, opts) do
      next_after =
        if length(items) == opts[:limit], do: List.last(items).notification.id

      json(conn, %{data: Enum.map(items, &item_json/1), next_after: next_after})
    end
  end

  @doc "Marks notifications read."
  def read(conn, params) do
    with {:ok, selection} <- selection(params),
         {:ok, count} <- Notifications.mark_read(conn.assigns.current_scope, selection) do
      json(conn, %{data: %{read_count: count}})
    end
  end

  defp selection(%{"ids" => ids} = params) when not is_map_key(params, "all"),
    do: if(is_list(ids), do: {:ok, %{ids: ids}}, else: {:error, {:invalid, :ids}})

  defp selection(%{"all" => true} = params) when not is_map_key(params, "ids"),
    do: {:ok, %{all: true}}

  defp selection(_params), do: {:error, {:invalid, :ids}}

  defp list_opts(params) do
    with {:ok, unread} <- boolean(params["unread"], :unread),
         {:ok, limit} <- integer(params["limit"], :limit) do
      {:ok,
       [unread: unread, kind: params["kind"], limit: limit || 100, after: params["after"]]
       |> Enum.reject(fn {_k, v} -> is_nil(v) end)}
    end
  end

  defp boolean(nil, _field), do: {:ok, false}
  defp boolean(value, _field) when value in ["true", true], do: {:ok, true}
  defp boolean(value, _field) when value in ["false", false], do: {:ok, false}
  defp boolean(_value, field), do: {:error, {:invalid, field}}

  defp integer(nil, _field), do: {:ok, nil}

  defp integer(value, field) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> {:ok, n}
      _ -> {:error, {:invalid, field}}
    end
  end

  defp integer(_value, field), do: {:error, {:invalid, field}}

  defp item_json(%{notification: n, kind: kind, rendered: rendered}) do
    links = Notifications.config(:links, GoodBaseWeb.NotificationLinks)

    %{
      id: n.id,
      kind: n.kind,
      kind_label: kind.label,
      title: rendered.title,
      body: rendered.body,
      path: rendered.path && links.absolute_url(rendered.path),
      subject: n.subject_type && %{type: n.subject_type, id: n.subject_id},
      actor_user_id: n.actor_user_id,
      read_at: n.read_at,
      inserted_at: n.inserted_at
    }
  end
end
