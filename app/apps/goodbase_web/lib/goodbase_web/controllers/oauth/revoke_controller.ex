defmodule GoodBaseWeb.Oauth.RevokeController do
  @moduledoc """
  OAuth token revocation endpoint.
  """

  @behaviour Boruta.Oauth.RevokeApplication

  use GoodBaseWeb, :controller

  alias Boruta.Oauth.Error

  plug GoodBaseWeb.Plugs.RateLimit,
       [bucket: :oauth_token, by: :ip, format: :oauth] when action in [:revoke]

  @doc "Revokes an access or refresh token."
  def revoke(%Plug.Conn{} = conn, _params) do
    conn |> Boruta.Oauth.revoke(__MODULE__)
  end

  @impl Boruta.Oauth.RevokeApplication
  def revoke_success(%Plug.Conn{} = conn) do
    send_resp(conn, 200, "")
  end

  @impl Boruta.Oauth.RevokeApplication
  def revoke_error(conn, %Error{status: status, error: error, error_description: description}) do
    conn
    |> put_status(status)
    |> json(%{"error" => error, "error_description" => description})
  end
end
