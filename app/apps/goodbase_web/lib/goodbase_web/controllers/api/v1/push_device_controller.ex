defmodule GoodBaseWeb.Api.V1.PushDeviceController do
  @moduledoc "Manages the OAuth user's installations across all their accounts."
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Notifications.PushDevices
  alias GoodBaseWeb.Schemas.{ErrorResponse, PushDeviceRequest, ValidationErrorResponse}

  action_fallback GoodBaseWeb.FallbackController

  tags(["Notifications"])

  access(:update, scope: :write, permission: nil, user_scoped: true)
  access(:delete, scope: :write, permission: nil, user_scoped: true)

  operation(:update,
    operation_id: "registerPushDevice",
    "x-goodbase": %{kind: "action", cache: %{persist: false}},
    summary: "Register or refresh your APNs device token",
    description: "OAuth only. One installation receives pushes across your active accounts.",
    parameters: [
      installation_id: [
        in: :path,
        type: :string,
        description: "Installation UUID",
        required: true
      ]
    ],
    request_body: {"Device", "application/json", PushDeviceRequest, required: true},
    responses: [
      no_content: "Device registered",
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden: {"Requires OAuth with api:write", "application/json", ErrorResponse},
      not_found: {"Push disabled", "application/json", ErrorResponse},
      conflict: {"Registration conflict", "application/json", ErrorResponse},
      unprocessable_entity:
        {"Invalid installation or token", "application/json", ValidationErrorResponse}
    ]
  )

  operation(:delete,
    operation_id: "unregisterPushDevice",
    "x-goodbase": %{kind: "action", cache: %{persist: false}},
    summary: "Unregister your APNs installation",
    description: "OAuth only. Idempotent, including when push is disabled.",
    parameters: [
      installation_id: [
        in: :path,
        type: :string,
        description: "Installation UUID",
        required: true
      ]
    ],
    responses: [
      no_content: "Device unregistered",
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden: {"Requires OAuth with api:write", "application/json", ErrorResponse},
      unprocessable_entity: {"Invalid installation", "application/json", ValidationErrorResponse}
    ]
  )

  @doc "Registers the installation, replacing its previous token."
  def update(conn, %{"installation_id" => id}) do
    with :ok <- oauth_only(conn),
         :ok <- PushDevices.register(conn.assigns.current_scope, id, conn.body_params["token"]) do
      send_resp(conn, :no_content, "")
    end
  end

  @doc "Removes only the caller's registration."
  def delete(conn, %{"installation_id" => id}) do
    with :ok <- oauth_only(conn),
         :ok <- PushDevices.unregister(conn.assigns.current_scope, id) do
      send_resp(conn, :no_content, "")
    end
  end

  defp oauth_only(%{assigns: %{current_oauth_token: %{}}}), do: :ok
  defp oauth_only(_), do: {:error, :forbidden}
end
