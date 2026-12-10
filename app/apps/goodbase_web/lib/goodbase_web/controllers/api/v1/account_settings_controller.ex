defmodule GoodBaseWeb.Api.V1.AccountSettingsController do
  @moduledoc """
  The account's default settings (such as its default time zone).
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Accounts

  alias GoodBaseWeb.Schemas.{
    AccountSettingsResponse,
    AccountSettingsUpdateRequest,
    ErrorResponse,
    ValidationErrorResponse
  }

  action_fallback GoodBaseWeb.FallbackController

  tags(["Account"])

  access(:show, scope: :read, permission: nil)
  access(:update, scope: :write, permission: "account:manage")

  @fields ~w(time_zone)

  operation(:show,
    summary: "Get the account's settings",
    description: "Returns the default settings for the key's account.",
    responses: [
      ok: {"Account settings", "application/json", AccountSettingsResponse},
      unauthorized: {"Missing or invalid API key", "application/json", ErrorResponse}
    ]
  )

  operation(:update,
    summary: "Change the account's settings",
    description: "Updates the default settings for the key's account. Requires `account:manage`.",
    request_body: {"Changes", "application/json", AccountSettingsUpdateRequest},
    responses: [
      ok: {"Updated account settings", "application/json", AccountSettingsResponse},
      unauthorized: {"Missing or invalid API key", "application/json", ErrorResponse},
      forbidden: {"Insufficient permissions", "application/json", ErrorResponse},
      unprocessable_entity: {"An invalid field", "application/json", ValidationErrorResponse}
    ]
  )

  @doc "Shows the account's settings."
  def show(conn, _params) do
    account = conn.assigns.current_account
    json(conn, %{data: render_settings(account)})
  end

  @doc "Updates the account's settings."
  def update(conn, params) do
    with {:ok, account} <-
           Accounts.update_account_settings(
             conn.assigns.current_scope,
             Map.take(params, @fields)
           ) do
      json(conn, %{data: render_settings(account)})
    end
  end

  defp render_settings(account) do
    %{time_zone: account.time_zone}
  end
end
