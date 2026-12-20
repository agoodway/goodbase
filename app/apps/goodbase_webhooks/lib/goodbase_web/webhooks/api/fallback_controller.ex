defmodule GoodBaseWeb.Webhooks.Api.FallbackController do
  @moduledoc """
  The webhooks API's fallback: the errors only webhooks return, then
  `GoodBaseWeb.FallbackController` for the rest.

  A refusal from `GoodBase.Webhooks` (`:unauthorized`) is a 403 here: the
  key already authenticated, so only the member's permission can be
  missing.
  """
  use GoodBaseWeb, :controller

  @doc "Renders a webhooks error as JSON."
  def call(conn, {:error, :unauthorized}),
    do: GoodBaseWeb.FallbackController.call(conn, {:error, :forbidden})

  def call(conn, {:error, :endpoint_disabled}),
    do: detail(conn, :conflict, "The endpoint is off. Turn it on first.")

  def call(conn, {:error, :handler_ineligible}),
    do: detail(conn, :conflict, "This handler is no longer eligible for this endpoint.")

  def call(conn, {:error, :grant_required}),
    do: detail(conn, :conflict, "Bind the endpoint to a service account first.")

  def call(conn, {:error, :grant_revoked}),
    do: detail(conn, :conflict, "The event's service account grant was revoked.")

  def call(conn, {:error, :not_an_action}),
    do: detail(conn, :conflict, "This endpoint's handler takes no service account.")

  def call(conn, {:error, :invalid_service_account}),
    do: GoodBaseWeb.FallbackController.call(conn, {:error, {:invalid, :service_account_id}})

  def call(conn, {:error, :invalid_reason}),
    do: GoodBaseWeb.FallbackController.call(conn, {:error, {:invalid, :reason}})

  def call(conn, {:error, :unknown_event_type}),
    do: GoodBaseWeb.FallbackController.call(conn, {:error, {:invalid, :type}})

  def call(conn, {:error, :payload_too_large}),
    do: detail(conn, :unprocessable_entity, "The event is larger than 256 KB.")

  def call(conn, other), do: GoodBaseWeb.FallbackController.call(conn, other)

  defp detail(conn, status, message) do
    conn |> put_status(status) |> json(%{errors: %{detail: message}})
  end
end
