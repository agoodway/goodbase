defmodule GoodBaseWeb.Api.V1.NotificationPreferenceController do
  @moduledoc """
  The caller's notification preferences in the account.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Notifications

  alias GoodBaseWeb.Schemas.{
    ErrorResponse,
    NotificationPreferencesResponse,
    NotificationPreferencesUpdateRequest,
    ValidationErrorResponse
  }

  action_fallback GoodBaseWeb.FallbackController

  tags(["Notifications"])

  access(:show, scope: :read, permission: nil)
  access(:update, scope: :write, permission: nil)

  operation(:show,
    summary: "Get your notification preferences",
    "x-goodbase": %{kind: "query", resource: "notification_preferences", cache: %{persist: true}},
    description:
      "For every kind and channel: the delivery, whether it is the default or your " <>
        "override, and whether your roles let you receive the kind.",
    responses: [
      ok: {"Preferences", "application/json", NotificationPreferencesResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse}
    ]
  )

  operation(:update,
    summary: "Change your notification preferences",
    "x-goodbase": %{kind: "mutation", invalidates: ["notification_preferences"]},
    description:
      "Applies every entry or none. A null delivery resets the kind's channel to its default.",
    request_body: {"Changes", "application/json", NotificationPreferencesUpdateRequest},
    responses: [
      ok: {"Preferences after the change", "application/json", NotificationPreferencesResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      unprocessable_entity: {"An invalid entry", "application/json", ValidationErrorResponse}
    ]
  )

  @doc "Shows the caller's preferences."
  def show(conn, _params) do
    json(conn, %{data: render_preferences(Notifications.preferences(conn.assigns.current_scope))})
  end

  @doc "Changes the caller's preferences."
  def update(conn, %{"entries" => entries}) when is_list(entries) do
    with {:ok, preferences} <-
           Notifications.update_preferences(conn.assigns.current_scope, entries) do
      json(conn, %{data: render_preferences(preferences)})
    end
  end

  def update(_conn, _params), do: {:error, {:invalid, :entries}}

  defp render_preferences(preferences) do
    for p <- preferences do
      p |> Map.take([:allowed, :in_app, :email, :push]) |> Map.put(:kind, p.kind.name)
    end
  end
end
