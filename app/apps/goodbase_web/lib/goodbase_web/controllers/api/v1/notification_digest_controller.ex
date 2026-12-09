defmodule GoodBaseWeb.Api.V1.NotificationDigestController do
  @moduledoc """
  The caller's notification digest schedule in the key's account.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Notifications

  alias GoodBaseWeb.Schemas.{
    ErrorResponse,
    NotificationDigestResponse,
    NotificationDigestUpdateRequest,
    ValidationErrorResponse
  }

  action_fallback GoodBaseWeb.FallbackController

  tags(["Notifications"])

  access(:show, scope: :read, permission: nil)
  access(:update, scope: :write, permission: nil)

  @fields ~w(cadence weekday send_time time_zone enabled)

  operation(:show,
    summary: "Get your digest schedule",
    description:
      "When your digest email is sent. Without a saved schedule this is the default, " <>
        "with `active: false`; reading it saves nothing.",
    responses: [
      ok: {"Digest schedule", "application/json", NotificationDigestResponse},
      unauthorized: {"Missing or invalid API key", "application/json", ErrorResponse}
    ]
  )

  operation(:update,
    summary: "Change your digest schedule",
    description:
      "Changes the fields given and keeps the others. The next send time is recomputed.",
    request_body: {"Changes", "application/json", NotificationDigestUpdateRequest},
    responses: [
      ok: {"Digest schedule after the change", "application/json", NotificationDigestResponse},
      unauthorized: {"Missing or invalid API key", "application/json", ErrorResponse},
      unprocessable_entity: {"An invalid field", "application/json", ValidationErrorResponse}
    ]
  )

  @doc "Shows the caller's digest schedule."
  def show(conn, _params) do
    json(conn, %{data: render_schedule(Notifications.digest_schedule(conn.assigns.current_scope))})
  end

  @doc "Changes the caller's digest schedule."
  def update(conn, params) do
    with {:ok, schedule} <-
           Notifications.update_digest_schedule(
             conn.assigns.current_scope,
             Map.take(params, @fields)
           ) do
      json(conn, %{data: render_schedule(schedule)})
    end
  end

  defp render_schedule(schedule) do
    %{
      cadence: schedule.cadence,
      weekday: schedule.weekday,
      send_time: Calendar.strftime(schedule.send_time, "%H:%M"),
      time_zone: schedule.time_zone,
      enabled: schedule.enabled,
      next_send_at: schedule.next_send_at,
      active: schedule.active
    }
  end
end
