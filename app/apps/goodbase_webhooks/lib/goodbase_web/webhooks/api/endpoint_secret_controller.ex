defmodule GoodBaseWeb.Webhooks.Api.EndpointSecretController do
  @moduledoc """
  An endpoint's signing secret. Both actions need a key with `api:write`,
  so a read-only key never obtains a secret.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Webhooks
  alias GoodBaseWeb.Schemas.ErrorResponse
  alias GoodBaseWeb.Webhooks.Api.JSON
  alias GoodBaseWeb.Webhooks.Schemas.WebhookSecretResponse

  action_fallback GoodBaseWeb.Webhooks.Api.FallbackController

  tags(["Webhooks"])

  access(:show, scope: :write, permission: "webhooks:manage", cross_account: true)
  access(:rotate, scope: :write, permission: "webhooks:manage", cross_account: true)

  @id [id: [in: :path, type: :string, required: true, description: "Endpoint id"]]
  @responses [
    ok: {"Secrets", "application/json", WebhookSecretResponse},
    unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
    forbidden: {"Missing scope or permission", "application/json", ErrorResponse},
    not_found: {"No such endpoint in this account", "application/json", ErrorResponse}
  ]

  operation(:show,
    summary: "Reveal a webhook endpoint's secret",
    description:
      "The current secret, and the previous one with its expiry while it still signs. " <>
        "Needs a key with write access.",
    parameters: @id,
    responses: @responses
  )

  operation(:rotate,
    summary: "Rotate a webhook endpoint's secret",
    description: "Issues a new secret. The current one keeps signing beside it for 24 hours.",
    parameters: @id,
    responses: @responses
  )

  @doc "Reveals the secret."
  def show(conn, %{"id" => id}) do
    with {:ok, secrets} <- Webhooks.reveal_secret(conn.assigns.current_scope, id) do
      json(conn, %{data: JSON.secrets(secrets)})
    end
  end

  @doc "Rotates the secret and returns the new one."
  def rotate(conn, %{"id" => id}) do
    scope = conn.assigns.current_scope

    with {:ok, _endpoint} <- Webhooks.rotate_secret(scope, id),
         {:ok, secrets} <- Webhooks.reveal_secret(scope, id) do
      json(conn, %{data: JSON.secrets(secrets)})
    end
  end
end
