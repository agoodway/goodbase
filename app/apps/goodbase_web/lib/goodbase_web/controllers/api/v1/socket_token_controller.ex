defmodule GoodBaseWeb.Api.V1.SocketTokenController do
  @moduledoc """
  Mints a short-lived `Phoenix.Token` for connecting to `GoodBaseWeb.ApiSocket`
  (`/api/v1/socket`) without placing long-lived OAuth access tokens in WebSocket
  query strings. For signed-in users only: API keys get 403.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Oauth.GrantLifecycle
  alias GoodBaseWeb.ApiSocket
  alias GoodBaseWeb.Schemas.{ErrorResponse, SocketTokenResponse}

  action_fallback GoodBaseWeb.FallbackController

  tags(["Realtime"])

  access(:create, scope: :read, permission: nil, user_scoped: true)

  operation(:create,
    summary: "Mint a WebSocket handshake token",
    "x-goodbase": %{kind: "action", cache: %{persist: false}},
    description:
      "Returns a short-lived signed token (60 seconds) for opening a Phoenix Channels connection at `/api/v1/socket`. Needs an OAuth 2.1 access token: service accounts and admin API keys get 403.",
    responses: [
      ok: {"Signed socket token", "application/json", SocketTokenResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
      forbidden:
        {"Insufficient scope or disallowed credential", "application/json", ErrorResponse}
    ]
  )

  @doc "Mints a short-lived Phoenix.Token for `/api/v1/socket`."
  def create(conn, _params) do
    proof = conn.assigns.current_oauth_token.proof

    case GrantLifecycle.verify(proof, ["api:read"]) do
      {:ok, _user} ->
        sign(conn, %{v: 2, auth: :oauth, proof: proof})

      {:error, :unavailable} ->
        conn |> put_status(503) |> json(%{errors: %{detail: "Authorization unavailable"}})

      {:error, :insufficient_scope} ->
        conn |> put_status(403) |> json(%{errors: %{detail: "Insufficient scope"}})

      _ ->
        conn |> put_status(401) |> json(%{errors: %{detail: "Invalid credential"}})
    end
  end

  defp sign(conn, payload) do
    token = ApiSocket.sign_token(payload)

    json(conn, %{
      data: %{
        token: token,
        expires_in: ApiSocket.token_ttl_seconds()
      }
    })
  end
end
