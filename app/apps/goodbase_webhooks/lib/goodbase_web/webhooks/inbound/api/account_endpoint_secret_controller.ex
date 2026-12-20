defmodule GoodBaseWeb.Webhooks.Inbound.Api.AccountEndpointSecretController do
  @moduledoc """
  Reveal and rotate an account inbound webhook endpoint's signing secret.
  Both actions require `api:write` and `inbound_webhooks:manage`.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Webhooks.Inbound
  alias GoodBaseWeb.Schemas.{ErrorResponse, ValidationErrorResponse}
  alias GoodBaseWeb.Webhooks.Inbound.Api.JSON
  alias GoodBaseWeb.Webhooks.Inbound.Schemas.InboundWebhookSecretRotateRequest
  alias GoodBaseWeb.Webhooks.Schemas.WebhookSecretResponse

  action_fallback GoodBaseWeb.Webhooks.Api.FallbackController

  tags(["Inbound Webhooks"])

  access(:show, scope: :write, permission: "inbound_webhooks:manage", service_account: false)
  access(:rotate, scope: :write, permission: "inbound_webhooks:manage", service_account: false)

  @id [id: [in: :path, type: :string, required: true, description: "Inbound endpoint id"]]
  @unauthorized {"Missing or invalid credential", "application/json", ErrorResponse}
  @forbidden {"Missing scope or permission", "application/json", ErrorResponse}
  @not_found {"No such inbound endpoint in this account", "application/json", ErrorResponse}

  operation(:show,
    summary: "Reveal an account inbound webhook endpoint's secret",
    description:
      "Returns the current secret and any unexpired previous secret. Requires `api:write` and `inbound_webhooks:manage`.",
    parameters: @id,
    responses: [
      ok: {"Secrets", "application/json", WebhookSecretResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found
    ]
  )

  operation(:rotate,
    summary: "Rotate an account inbound webhook endpoint's secret",
    description:
      "Rotates the secret (generates a new one unless `secret` is provided) with an optional " <>
        "`overlap_hours` (default 24; 0 revokes the previous secret immediately).",
    parameters: @id,
    request_body: {"Rotation options", "application/json", InboundWebhookSecretRotateRequest},
    responses: [
      ok: {"Secrets", "application/json", WebhookSecretResponse},
      unauthorized: @unauthorized,
      forbidden: @forbidden,
      not_found: @not_found,
      unprocessable_entity:
        {"Invalid secret or overlap", "application/json", ValidationErrorResponse}
    ]
  )

  @doc "Reveals an account inbound endpoint's secret."
  def show(conn, %{"id" => id}) do
    with {:ok, secrets} <- Inbound.reveal_account_secret(conn.assigns.current_scope, id) do
      json(conn, %{data: JSON.secrets(secrets)})
    end
  end

  @doc "Rotates an account inbound endpoint's secret."
  def rotate(conn, %{"id" => id} = params) do
    scope = conn.assigns.current_scope
    attrs = Map.take(params, ["secret", "overlap_hours"])

    with {:ok, _endpoint} <- Inbound.rotate_account_secret(scope, id, attrs),
         {:ok, secrets} <- Inbound.reveal_account_secret(scope, id) do
      json(conn, %{data: JSON.secrets(secrets)})
    end
  end
end
