defmodule GoodBaseWeb.Api.V1.PreferencesController do
  @moduledoc """
  The caller's personal preferences (such as time zone).
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Accounts
  alias GoodBase.TimeZone

  alias GoodBaseWeb.Schemas.{
    ErrorResponse,
    UserPreferencesResponse,
    UserPreferencesUpdateRequest,
    ValidationErrorResponse
  }

  action_fallback GoodBaseWeb.FallbackController

  tags(["Preferences"])

  access(:show, scope: :read, permission: nil)
  access(:update, scope: :write, permission: nil)

  @fields ~w(time_zone)

  operation(:show,
    summary: "Get your personal preferences",
    description:
      "Returns the caller's personal preferences, including their personal time zone " <>
        "and the resolved effective time zone.",
    responses: [
      ok: {"User preferences", "application/json", UserPreferencesResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse}
    ]
  )

  operation(:update,
    summary: "Change your personal preferences",
    "x-goodbase": %{kind: "mutation", invalidates: ["me"]},
    description:
      "Updates the caller's personal preferences. Pass `null` or `\"\"` for `time_zone` " <>
        "to inherit the account's default time zone.",
    request_body: {"Changes", "application/json", UserPreferencesUpdateRequest},
    responses: [
      ok: {"Updated user preferences", "application/json", UserPreferencesResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      unprocessable_entity: {"An invalid field", "application/json", ValidationErrorResponse}
    ]
  )

  @doc "Shows the caller's personal preferences."
  def show(conn, _params) do
    scope = conn.assigns.current_scope
    json(conn, %{data: render_preferences(scope)})
  end

  @doc "Updates the caller's personal preferences."
  def update(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, user} <- Accounts.update_user_preferences(scope, Map.take(params, @fields)) do
      json(conn, %{data: render_preferences(%{scope | user: user})})
    end
  end

  defp render_preferences(scope) do
    %{
      time_zone: scope.user.time_zone,
      effective_time_zone: TimeZone.effective(scope)
    }
  end
end
